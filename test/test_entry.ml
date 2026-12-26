open A2a_client

let ok = Test_client.ok

let test_invalid_urls () =
  List.iter
    (fun url ->
      match with_client url (fun _ -> Alcotest.fail "must not connect") with
      | Error (Error.Invalid_url m) ->
          Alcotest.(check bool) "url not repeated" false (Test_codec.contains ~sub:"SECRET" m)
      | Ok () -> assert false
      | Error e -> Alcotest.failf "%s: %s" url (Error.to_string e))
    [ ""; "localhost:9999"; "agent.test"; "ftp://user:SECRET@agent.test"; "http://"; "https:///path" ]

let with_env f =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env and net = Memory_net.create () in
  Eio.Switch.run @@ fun sw ->
  let peers = ref [] in
  let port = Test_http.serve ~sw net (Test_pool.handler ~clock ~peers) in
  let env = object method net = net method mono_clock = clock method unrelated = () end in
  f ~sw ~env ~url:(Printf.sprintf " HTTP://127.0.0.1:%d " port) ~connections:(fun () -> List.length !peers)

let test_connect_env () =
  with_env @@ fun ~sw ~env ~url ~connections ->
  let send c = ignore (ok "send" (send_text_and_wait c ~timeout:5. "hi")) in
  let c = ok "connect" (connect_env env url) in
  send c;
  Alcotest.(check int) "a connection per request" 2 (connections ());
  let c = ok "connect" (connect_env ~sw env url) in
  send c;
  send c;
  Alcotest.(check int) "kept alive with ~sw" 3 (connections ())

let test_runtime () =
  Alcotest.(check (list int)) "results in order" [ 1; 2; 3 ]
    (Runtime.run (fun rt ->
         Runtime.all rt [ (fun () -> Eio.Fiber.yield (); 1); (fun () -> 2); (fun () -> 3) ]));
  (* A closed TCP port can time out instead of refusing a connection. *)
  let auth = Auth.dynamic (fun () -> failwith "credentials unavailable") in
  match with_client ~auth "http://agent.test" (fun _ -> Ok ()) with
  | Error (Error.Authentication_failed _) -> ()
  | Ok () -> Alcotest.fail "expected an error"
  | Error e -> Alcotest.fail (Error.to_string e)

let test_send_text_and_wait () =
  Test_client.run @@ fun clock ->
  let transport, rec_ =
    Mock.transport ~clock (fun req ->
        let id = Mock.request_id req in
        Mock.json_reply
          (match Test_client.meth req with
           | "SendMessage" ->
               Mock.result_envelope ~id (`Assoc [ ("task", Test_client.task_json "t-1" "WORKING") ])
           | _ -> Mock.result_envelope ~id (Test_client.task_json "t-1" "COMPLETED")))
  in
  let client = create ~clock ~transport Test_client.endpoint in
  (match
     send_text_and_wait client ~tenant:"acme" ~context_id:(Context_id.of_string "c")
       ~task_id:(Task_id.of_string "t-1") ~metadata:[ ("k", `Int 1) ] ~history_length:2 ~timeout:60. "hi"
   with
   | Ok (Outcome.Completed _) -> ()
   | _ -> Alcotest.fail "expected Completed");
  match List.rev_map Test_client.params rec_.requests with
  | [ send; get ] ->
      let s path = Test_client.member path send in
      Alcotest.(check bool) "tenant" true (s [ "tenant" ] = `String "acme");
      Alcotest.(check bool) "context" true (s [ "message"; "contextId" ] = `String "c");
      Alcotest.(check bool) "task" true (s [ "message"; "taskId" ] = `String "t-1");
      Alcotest.(check bool) "metadata" true (s [ "metadata" ] = `Assoc [ ("k", `Int 1) ]);
      Alcotest.(check string) "poll" {|{"tenant":"acme","id":"t-1","historyLength":2}|} (Yojson.Safe.to_string get)
  | _ -> Alcotest.fail "expected two requests"

let tests =
  [ ("invalid URLs", `Quick, test_invalid_urls); ("connect_env", `Quick, test_connect_env);
    ("Runtime and with_client", `Quick, test_runtime);
    ("send_text_and_wait", `Quick, test_send_text_and_wait) ]
