open A2a_client
open Test_client

let get_error = function
  | Error e -> e
  | Ok _ -> Alcotest.fail "expected an error"

let check_delivery name expected error =
  Alcotest.(check bool) name true (Error.delivery_state error = expected)

let test_no_duplicate_send () =
  List.iter (fun protocol ->
      Eio_mock.Backend.run_full @@ fun env ->
      let clock = env#mono_clock and net = Memory_net.create () in
      Eio.Switch.run @@ fun sw ->
      let socket, port = Test_http.listen ~sw net in
      let accepted = ref 0 and messages = ref [] in
      let receive reader =
        let req = Test_pool.read_request_from reader in
        let params = if Protocol.binding protocol = Jsonrpc then Yojson.Safe.Util.member "params" req else req in
        let message_id = Yojson.Safe.Util.(params |> member "message" |> member "messageId" |> to_string) in
        messages := message_id :: !messages;
        req
      in
      let task = Task.make ~id:(Task_id.of_string "t-1") (Task_status.make Completed) in
      let respond flow request =
        let result = match Protocol.version protocol with
          | V0_3 -> Codec_v0_3.send_message_response_to_json (Task task)
          | V1_0 -> Codec.send_message_response_to_json (Task task)
        in
        let body = if Protocol.binding protocol = Jsonrpc then
            Mock.result_envelope ~id:Yojson.Safe.Util.(request |> member "id" |> to_string) result
          else Yojson.Safe.to_string result in
        Eio.Flow.copy_string
          (Printf.sprintf "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: %d\r\n\r\n%s"
             (String.length body) body) flow
      in
      Eio.Fiber.fork_daemon ~sw (fun () ->
          Eio.Switch.run (fun sw ->
              let flow, _ = Eio.Net.accept ~sw socket in
              incr accepted;
              let reader = Eio.Buf_read.of_flow ~max_size:1_000_000 flow in
              respond flow (receive reader);
              ignore (receive reader));
          Eio.Switch.run (fun sw ->
              let flow, _ = Eio.Net.accept ~sw socket in
              incr accepted;
              respond flow (receive (Eio.Buf_read.of_flow ~max_size:1_000_000 flow)));
          `Stop_daemon);
      let transport = Transport.pooled ~sw ~clock net in
      let client = create ~clock ~transport ~protocol
          (Uri.of_string (Printf.sprintf "http://127.0.0.1:%d/rpc" port)) in
      ignore (ok "warmup" (send_text client "warmup"));
      let error = get_error (send_text client "perform an operation") in
      check_delivery "outcome is ambiguous" Error.Possibly_sent error;
      Alcotest.(check int) "one connection" 1 !accepted;
      Alcotest.(check int) "one mutation after warmup" 2 (List.length !messages);
      Alcotest.(check (option string)) "message id preserved"
        (Some (List.hd !messages)) (Option.map Message_id.to_string (Error.message_id error)))
    [ Protocol.V1_0 Jsonrpc; V1_0 Http_json; V0_3 ]

let test_recover_after_poll_failure () =
  run @@ fun clock ->
  let task_id = Task_id.of_string "t-1" and sent = ref 0 and polled = ref 0 in
  let transport, recorder = Mock.transport ~clock (fun req ->
      let id = Mock.request_id req in
      match meth req with
      | "SendMessage" ->
          incr sent;
          Mock.json_reply (Mock.result_envelope ~id (`Assoc [ ("task", task_json "t-1" "WORKING") ]))
      | "GetTask" ->
          incr polled;
          if !polled = 1 then raise (Eio.Net.err (Connection_failure (Refused (Memory_net.Memory_net "refused"))))
          else Mock.json_reply (Mock.result_envelope ~id (task_json "t-1" "COMPLETED"))
      | _ -> Alcotest.fail "unexpected request") in
  let client = create ~clock ~transport endpoint in
  let chat = Conversation.create ~timeout:10. client in
  let error = get_error (Conversation.ask chat "do it") in
  (match Error.delivery_state error, Error.cause error with
   | Accepted task, Transport_error { failure = Connect_failed; _ } ->
       Alcotest.(check string) "known task" (Task_id.to_string task_id) (Task_id.to_string task.id)
   | _ -> Alcotest.fail "accepted task must survive a failed poll");
  let sent_request = List.hd (List.rev recorder.requests) in
  let message_id = Yojson.Safe.Util.to_string (member [ "message"; "messageId" ] (params sent_request)) in
  Alcotest.(check (option string)) "original message id" (Some message_id)
    (Option.map Message_id.to_string (Error.message_id error));
  let _, outcome = ok "resume" (Conversation.resume chat error) in
  Alcotest.(check bool) "settled" true (Outcome.is_final outcome);
  Alcotest.(check int) "not resent" 1 !sent;
  Alcotest.(check int) "polled again" 2 !polled

let test_auth_failure () =
  run @@ fun clock ->
  let calls = ref 0 in
  let transport ~sw:_ _ = incr calls; failwith "unexpected request" in
  let auth = Auth.dynamic (fun () -> failwith "secret") in
  let client = create ~clock ~transport ~auth endpoint in
  let error = get_error (send_text_and_wait client ~timeout:3. "x") in
  check_delivery "not sent" Error.Not_sent error;
  Alcotest.(check bool) "typed auth failure" true
    (match Error.cause error with Authentication_failed _ -> true | _ -> false);
  Alcotest.(check int) "no request" 0 !calls;
  Alcotest.(check bool) "safe formatting" false
    (Test_codec.contains ~sub:"secret" (Format.asprintf "%a" Error.pp_safe error))

let test_stream_limit_and_identity () =
  run @@ fun clock ->
  let test ~config second =
    let delivered = ref 0 in
    let transport, recorder = Mock.transport ~clock (fun req ->
        let first = Test_reconnect.task req "WORKING" in
        Mock.sse_reply [ Mock.Chunk first; Mock.Chunk (second req) ]) in
    let client = create ~clock ~transport ~config endpoint in
    let error = get_error (send_streaming_message client ~accumulate:false
        ~on_event:(fun _ -> incr delivered) (Message.user_text "run")) in
    (match Error.delivery_state error, Error.cause error with
     | Accepted task, Invalid_response _ ->
         Alcotest.(check string) "original task" "t-1" (Task_id.to_string task.id)
     | _ -> Alcotest.fail "expected an invalid response and known task");
    Alcotest.(check int) "only first event delivered" 1 !delivered;
    Alcotest.(check int) "released" recorder.opened recorder.released
  in
  test ~config:(Config.make ~max_stream_bytes:512 ()) (fun _ -> String.make 1024 'x');
  test ~config:Config.default (fun req ->
      Test_reconnect.ev req (`Assoc [ ("task", task_json "foreign" "COMPLETED") ]));
  test ~config:Config.default (fun req ->
      Test_reconnect.ev req (`Assoc [ ("task", task_json ~ctx:"foreign" "t-1" "COMPLETED") ]));
  let transport, _ = Mock.transport ~clock (fun req ->
      Mock.json_reply (Mock.result_envelope ~id:(Mock.request_id req) (task_json "foreign" "COMPLETED"))) in
  get_task (create ~clock ~transport endpoint) (Task_id.of_string "t-1")
  |> expect_error "wrong task" (function Error.Invalid_response _ -> true | _ -> false)

let test_scope () =
  let client =
    run @@ fun clock ->
    Eio.Switch.run @@ fun scope ->
    create ~scope ~clock ~transport:(fun ~sw:_ _ -> Alcotest.fail "closed client used network") endpoint
  in
  List.iter (fun error -> check_delivery "closed before send" Error.Not_sent error;
      Alcotest.(check bool) "closed error" true (Error.cause error = Error.Client_closed))
    [ get_error (send_text client "x");
      get_error (send_text_and_wait client ~timeout:1. "x");
      get_error (send_streaming_message client (Message.user_text "x")) ];
  let runtime = Runtime.run Fun.id in
  let error = get_error (Runtime.connect runtime "http://agent.test") in
  Alcotest.(check bool) "closed runtime" true (Error.cause error = Error.Client_closed)

let test_bounded_reconnect () =
  run @@ fun clock ->
  let transport, recorder = Mock.transport ~clock (fun req ->
      Mock.sse_reply [ Mock.Chunk (Test_reconnect.task req "WORKING") ]) in
  let client = create ~clock ~transport ~reconnect:(Reconnect.make ~delay:0. ()) endpoint in
  send_streaming_message client (Message.user_text "run")
  |> expect_error "bounded even with progress" (function Error.Stream_ended _ -> true | _ -> false);
  Alcotest.(check int) "initial request plus 50 resumes" 51 (List.length recorder.requests)

let test_nonempty_ids () =
  Alcotest.(check bool) "empty task id" true (Task_id.of_string_opt "" = None);
  Alcotest.(check bool) "empty context id" true (Context_id.of_string_opt "" = None);
  Alcotest.(check bool) "empty message id" true (Message_id.of_string_opt "" = None);
  match Codec.decode_string Codec.message {|{"role":"ROLE_USER","referenceTaskIds":[""]}|} with
  | Error message -> Alcotest.(check bool) "indexed path" true
      (Test_codec.contains ~sub:"referenceTaskIds[0]" message)
  | Ok _ -> Alcotest.fail "empty reference task id"

let tests =
  [ "lost mutation response is not retried (all bindings)", `Quick, test_no_duplicate_send;
    "recover accepted turn after polling fails", `Quick, test_recover_after_poll_failure;
    "failed auth is never sent", `Quick, test_auth_failure;
    "stream byte budget and task identity", `Quick, test_stream_limit_and_identity;
    "client and runtime scope", `Quick, test_scope;
    "reconnect defaults are bounded", `Quick, test_bounded_reconnect;
    "ids cannot be empty", `Quick, test_nonempty_ids ]
