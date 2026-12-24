open A2a_client
open Test_client

let ev req j = Mock.sse_data (Mock.result_envelope ~id:(Mock.request_id req) j)
let task req state = ev req (`Assoc [ ("task", task_json "t-1" state) ])

let status req state =
  ev req
    (`Assoc
       [ ("statusUpdate",
           `Assoc
             [ ("taskId", `String "t-1"); ("contextId", `String "ctx-1");
               ("status", `Assoc [ ("state", `String ("TASK_STATE_" ^ state)) ]) ]) ])

let now clock = Mtime.to_uint64_ns (Eio.Time.Mono.now clock)
let seconds_since clock t0 = Int64.(to_float (sub (now clock) t0)) /. 1e9

let client ?(max_attempts = 3) ~clock transport =
  create ~clock ~transport ~reconnect:(Reconnect.make ~max_attempts ~delay:0.5 ()) endpoint

let methods (r : Mock.recorder) = List.rev_map meth r.requests

let test_resumes () =
  run @@ fun clock ->
  let transport, rec_ =
    Mock.transport ~clock (fun req ->
        match meth req with
        | "SendStreamingMessage" ->
            Mock.sse_reply [ Mock.Chunk ("id: 7\nretry: 2000\n" ^ task req "WORKING") ]
        | _ -> Mock.sse_reply [ Mock.Chunk (task req "WORKING"); Mock.Chunk (status req "COMPLETED") ])
  in
  let seen = ref [] in
  let t0 = now clock in
  (match
     send_streaming_message (client ~clock transport)
       ~on_event:(fun e -> seen := e :: !seen)
       (Message.user_text "go")
   with
   | Ok (Outcome.Completed t) -> Alcotest.(check string) "task" "t-1" (Task_id.to_string t.id)
   | Ok _ -> Alcotest.fail "expected Completed"
   | Error e -> Alcotest.fail (Error.to_string e));
  Alcotest.(check (list string)) "calls" [ "SendStreamingMessage"; "SubscribeToTask" ] (methods rec_);
  let resubscribe = List.hd rec_.requests in
  Alcotest.(check string) "same task" {|{"id":"t-1"}|} (Yojson.Safe.to_string (params resubscribe));
  Alcotest.(check (option string)) "Last-Event-ID" (Some "7") (header "last-event-id" resubscribe);
  Alcotest.(check int) "events" 3 (List.length !seen);
  Alcotest.(check bool) "honours the retry hint" true (seconds_since clock t0 >= 2.0)

let test_task_ended_meanwhile () =
  run @@ fun clock ->
  let subscribed = ref false in
  let transport, rec_ =
    Mock.transport ~clock (fun req ->
        match meth req with
        | "SubscribeToTask" when !subscribed ->
            Mock.json_reply (Mock.error_envelope ~id:(`String (Mock.request_id req)) (-32004) "terminal")
        | "GetTask" -> Mock.json_reply (Mock.result_envelope ~id:(Mock.request_id req) (task_json "t-1" "COMPLETED"))
        | _ ->
            subscribed := true;
            Mock.sse_reply [ Mock.Chunk (task req "WORKING") ])
  in
  let last = ref None in
  (match subscribe_to_task (client ~clock transport) ~on_event:(fun e -> last := Some e) (Task_id.of_string "t-1") with
   | Ok (Outcome.Completed _) -> ()
   | _ -> Alcotest.fail "expected Completed");
  Alcotest.(check (list string)) "calls" [ "SubscribeToTask"; "SubscribeToTask"; "GetTask" ] (methods rec_);
  match !last with
  | Some (Stream_response.Task t) -> Alcotest.(check bool) "snapshot delivered" true (Task.is_terminal t)
  | _ -> Alcotest.fail "expected the fetched task as the last event"

let test_refused_while_active () =
  run @@ fun clock ->
  let transport, rec_ =
    Mock.transport ~clock (fun req ->
        match meth req with
        | "SendStreamingMessage" -> Mock.sse_reply [ Mock.Chunk (task req "WORKING") ]
        | "SubscribeToTask" ->
            Mock.json_reply (Mock.error_envelope ~id:(`String (Mock.request_id req)) (-32004) "no")
        | _ -> Mock.json_reply (Mock.result_envelope ~id:(Mock.request_id req) (task_json "t-1" "WORKING")))
  in
  send_streaming_message (client ~max_attempts:2 ~clock transport) (Message.user_text "go")
  |> expect_error "bounded" (function Error.Stream_ended _ -> true | _ -> false);
  Alcotest.(check (list string)) "calls"
    [ "SendStreamingMessage"; "SubscribeToTask"; "GetTask"; "GetTask" ]
    (methods rec_)

let test_gives_up () =
  run @@ fun clock ->
  let transport, rec_ =
    Mock.transport ~clock (fun req ->
        match meth req with
        | "SendStreamingMessage" -> Mock.sse_reply [ Mock.Chunk (task req "WORKING") ]
        | _ -> Mock.sse_reply [ Mock.Raise (Failure "reset") ])
  in
  let t0 = now clock in
  send_streaming_message (client ~max_attempts:2 ~clock transport) (Message.user_text "go")
  |> expect_error "exhausted" (function Error.Transport_error _ -> true | _ -> false);
  Alcotest.(check int) "1 + 2 attempts" 3 (List.length rec_.requests);
  Alcotest.(check (float 1e-6)) "backoff 0.5 then 1" 1.5 (seconds_since clock t0);
  Alcotest.(check int) "every connection released" 3 rec_.released

let test_productive_attempts_reset () =
  run @@ fun clock ->
  let calls = ref 0 in
  let transport, rec_ =
    Mock.transport ~clock (fun req ->
        incr calls;
        if !calls < 4 then Mock.sse_reply [ Mock.Chunk (task req "WORKING") ]
        else Mock.sse_reply [ Mock.Chunk (status req "COMPLETED") ])
  in
  (match send_streaming_message (client ~max_attempts:1 ~clock transport) (Message.user_text "go") with
   | Ok (Outcome.Completed _) -> ()
   | _ -> Alcotest.fail "expected Completed");
  Alcotest.(check int) "kept going while streams delivered events" 4 (List.length rec_.requests)

let test_not_resumed () =
  run @@ fun clock ->
  let transport, rec_ = Mock.transport ~clock (fun _ -> Mock.sse_reply []) in
  send_streaming_message (client ~clock transport) (Message.user_text "go")
  |> expect_error "no task yet" (function Error.Stream_ended { last_task = None } -> true | _ -> false);
  Alcotest.(check int) "no retry without a task" 1 (List.length rec_.requests);
  let transport, rec_ =
    Mock.transport ~clock (fun req ->
        match meth req with
        | "SendStreamingMessage" -> Mock.sse_reply [ Mock.Chunk (task req "WORKING") ]
        | _ -> Mock.json_reply (Mock.error_envelope ~id:(`String (Mock.request_id req)) (-32001) "gone"))
  in
  send_streaming_message (client ~clock transport) (Message.user_text "go")
  |> expect_error "agent error" (function
       | Error.Rpc_error { code = Task_not_found; _ } -> true
       | _ -> false);
  Alcotest.(check int) "agent errors end it" 2 (List.length rec_.requests);
  let transport, rec_ =
    Mock.transport ~clock (fun req -> Mock.sse_reply [ Mock.Chunk (task req "WORKING") ])
  in
  send_streaming_message (create ~clock ~transport endpoint) (Message.user_text "go")
  |> expect_error "default policy" (function Error.Stream_ended _ -> true | _ -> false);
  Alcotest.(check int) "off by default" 1 (List.length rec_.requests);
  match Reconnect.make ~backoff:0.5 () with
  | exception Invalid_argument _ -> ()
  | _ -> Alcotest.fail "expected Invalid_argument"

let test_total_limits () =
  let attempts reconnect =
    run @@ fun clock ->
    let transport, rec_ =
      Mock.transport ~clock (fun req -> Mock.sse_reply [ Mock.Chunk (task req "WORKING"); Mock.Sleep 2. ])
    in
    let t0 = now clock in
    send_streaming_message (create ~clock ~transport ~reconnect endpoint) (Message.user_text "go")
    |> expect_error "limited" (function Error.Stream_ended { last_task = Some _ } -> true | _ -> false);
    (List.length rec_.requests, seconds_since clock t0)
  in
  let n, _ = attempts (Reconnect.make ~max_attempts:1 ~max_total_attempts:3 ()) in
  Alcotest.(check int) "1 + 3 attempts despite progress" 4 n;
  let n, _ = attempts (Reconnect.make ~max_total_attempts:0 ()) in
  Alcotest.(check int) "no attempt" 1 n;
  (* Interrupted at 2 s; attempts start at 3, 6 and 9 s; the next one
     would start 10 s after the interruption, and is not waited for. *)
  let n, elapsed = attempts (Reconnect.make ~max_elapsed:9.5 ()) in
  Alcotest.(check int) "until max_elapsed" 4 n;
  Alcotest.(check (float 1e-6)) "without sleeping past it" 11. elapsed;
  List.iter
    (fun make -> match make () with
       | exception Invalid_argument _ -> ()
       | (_ : Reconnect.t) -> Alcotest.fail "expected Invalid_argument")
    [ (fun () -> Reconnect.make ~max_total_attempts:(-1) ());
      (fun () -> Reconnect.make ~max_elapsed:(-1.) ());
      (fun () -> Reconnect.make ~max_delay:(-1.) ()) ]

let test_reconnect_wakes_after_deadline () =
  Eio_mock.Backend.run_full @@ fun env ->
  let clock = env#mono_clock in
  let transport, rec_ =
    Mock.transport ~clock (fun req -> Mock.sse_reply [ Mock.Chunk (task req "WORKING") ])
  in
  let reconnect = Reconnect.make ~delay:1. ~max_elapsed:2. () in
  let clock_with_delay =
    let module Clock = struct
      type t = Eio_mock.Clock.Mono.t
      type time = Mtime.t
      let now = Eio.Time.Mono.now
      let sleep_until clock time =
        let delayed = Option.get (Mtime.add_span time (Mtime.Span.of_uint64_ns 2_000_000_000L)) in
        Eio.Time.Mono.sleep_until clock delayed
    end in
    Eio.Resource.T (clock, Eio.Time.Pi.clock (module Clock))
  in
  send_streaming_message
    (create ~clock:clock_with_delay ~transport ~reconnect ~timeout:Float.infinity endpoint)
    (Message.user_text "go")
  |> expect_error "deadline exceeded" (function Error.Stream_ended _ -> true | _ -> false);
  Alcotest.(check int) "no reconnect after deadline" 1 (List.length rec_.requests)

let test_live_stream_not_cut () =
  run @@ fun clock ->
  let transport, _ =
    Mock.transport ~clock (fun req ->
        match meth req with
        | "SendStreamingMessage" -> Mock.sse_reply [ Mock.Chunk (task req "WORKING") ]
        | _ -> Mock.sse_reply [ Mock.Chunk (task req "WORKING"); Mock.Sleep 100.; Mock.Chunk (status req "COMPLETED") ])
  in
  let reconnect = Reconnect.make ~max_elapsed:5. () in
  match send_streaming_message (create ~clock ~transport ~reconnect endpoint) (Message.user_text "go") with
  | Ok (Outcome.Completed _) -> ()
  | _ -> Alcotest.fail "expected Completed"

let tests =
  [ ("resumes with SubscribeToTask", `Quick, test_resumes);
    ("task ended while disconnected", `Quick, test_task_ended_meanwhile);
    ("refused while still active", `Quick, test_refused_while_active);
    ("gives up after max_attempts", `Quick, test_gives_up);
    ("productive attempts reset the count", `Quick, test_productive_attempts_reset);
    ("limits on the whole call", `Quick, test_total_limits);
    ("reconnect wakes after deadline", `Quick, test_reconnect_wakes_after_deadline);
    ("max_elapsed does not cut a stream", `Quick, test_live_stream_not_cut);
    ("not resumed", `Quick, test_not_resumed) ]
