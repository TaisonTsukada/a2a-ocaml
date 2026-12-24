open A2a_client

let ok = Test_http.ok

let handler ~clock ~peers ~port (((_, peer), req, body) as conn) =
  if not (List.mem peer !peers) then peers := peer :: !peers;
  let reply ?headers () =
    let j = Yojson.Safe.from_string (Eio.Buf_read.(parse_exn take_all) body ~max_size:1_000_000) in
    let id = Yojson.Safe.Util.(to_string (member "id" j)) in
    Test_http.respond_json ?headers
      (Mock.result_envelope ~id (`Assoc [ ("task", Test_http.task_json "t-1" "COMPLETED") ]))
  in
  match Http.Request.resource req with
  | "/close" -> reply ~headers:[ ("connection", "close") ] ()
  | "/slow" ->
      Eio.Time.Mono.sleep clock 0.05;
      reply ()
  | _ -> Test_http.handler ~clock ~port conn

let with_pool ?max_in_flight f =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env and net = Memory_net.create () in
  Eio.Switch.run @@ fun sw ->
  let peers = ref [] in
  let port = Test_http.serve ~sw net (handler ~clock ~peers) in
  let transport = Transport.pooled ?max_in_flight ~sw ~clock net in
  let client path = create ~clock ~transport (Uri.of_string (Printf.sprintf "http://127.0.0.1:%d%s" port path)) in
  f ~clock ~client ~connections:(fun () -> List.length !peers)

let send client = ignore (ok "send" (send_text client "hi"))

let test_reuse () =
  with_pool @@ fun ~clock ~client ~connections ->
  let c = client "/rpc" in
  send c;
  send c;
  send c;
  Alcotest.(check int) "sequential requests share a connection" 1 (connections ());
  (match send_streaming_message c (Message.user_text "go") with
   | Ok (Outcome.Completed _) -> ()
   | _ -> Alcotest.fail "expected Completed");
  Eio.Time.Mono.sleep clock 0.05;
  send c;
  Alcotest.(check int) "a finished stream is drained and reused" 1 (connections ());
  let slow = client "/slow" in
  Eio.Fiber.both (fun () -> send slow) (fun () -> send slow);
  Alcotest.(check int) "concurrent requests get their own" 2 (connections ());
  send c;
  send c;
  Alcotest.(check int) "both went back to the pool" 2 (connections ())

let test_not_reused () =
  with_pool @@ fun ~clock ~client ~connections ->
  let c = client "/rpc" in
  let got = ref false in
  Eio.Fiber.first
    (fun () -> ignore (subscribe_to_task c ~on_event:(fun _ -> got := true) (Task_id.of_string "t-1")))
    (fun () ->
      let rec wait () = if not !got then (Eio.Time.Mono.sleep clock 0.01; wait ()) in
      wait ());
  send c;
  Alcotest.(check int) "a cancelled stream's connection is closed" 2 (connections ());
  let closing = client "/close" in
  send closing;
  send closing;
  send closing;
  Alcotest.(check int) "Connection: close is honoured" 4 (connections ())

let read_request_from r =
  let rec headers len =
    match Eio.Buf_read.line r with
    | "" -> len
    | l -> (
        match String.split_on_char ':' l with
        | k :: v :: _ when String.lowercase_ascii k = "content-length" -> headers (int_of_string (String.trim v))
        | _ -> headers len)
  in
  let len = headers 0 in
  Yojson.Safe.from_string (Eio.Buf_read.take len r)

let read_request flow = read_request_from (Eio.Buf_read.of_flow ~max_size:1_000_000 flow)

let test_stale_connection () =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env and net = Memory_net.create () in
  Eio.Switch.run @@ fun sw ->
  let socket, port = Test_http.listen ~sw net in
  let accepted = ref 0 in
  Eio.Fiber.fork_daemon ~sw (fun () ->
      let rec loop () =
        Eio.Switch.run (fun sw ->
            let flow, _ = Eio.Net.accept ~sw socket in
            incr accepted;
            let request = read_request flow in
            let id = Yojson.Safe.Util.(to_string (member "id" request)) in
            let result = Test_http.task_json "t-1" "COMPLETED" in
            let result = if Yojson.Safe.Util.(to_string (member "method" request)) = "GetTask"
              then result else `Assoc [ ("task", result) ] in
            let body = Mock.result_envelope ~id result in
            Eio.Flow.copy_string
              (Printf.sprintf "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: %d\r\n\r\n%s"
                 (String.length body) body)
              flow);
        loop ()
      in
      loop ());
  let transport = Transport.pooled ~sw ~clock net in
  let c = create ~clock ~transport (Uri.of_string (Printf.sprintf "http://127.0.0.1:%d/rpc" port)) in
  send c;
  ignore (ok "get" (get_task c (Task_id.of_string "t-1")));
  Alcotest.(check int) "retried on a new connection" 2 !accepted

(* A stream that ends (terminal task) well before its body does: the rest
   is drained in the background and the connection reused. The large
   header grows cohttp-eio's read buffer so that body chunks exceed the
   drain buffer, as they can on a real socket. *)
let test_drain_large_remainder () =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env and net = Memory_net.create () in
  Eio.Switch.run @@ fun sw ->
  let socket, port = Test_http.listen ~sw net in
  let accepted = ref 0 and served = ref 0 in
  let padding = String.make 50_000 'x' in
  Eio.Fiber.fork_daemon ~sw (fun () ->
      let rec loop () =
        Eio.Switch.run (fun sw ->
            let flow, _ = Eio.Net.accept ~sw socket in
            incr accepted;
            let r = Eio.Buf_read.of_flow ~max_size:1_000_000 flow in
            let rec serve () =
              let j = read_request_from r in
              let str k = Yojson.Safe.Util.(to_string (member k j)) in
              let id = str "id" in
              incr served;
              let task state = `Assoc [ ("task", Test_http.task_json "t-1" state) ] in
              let response =
                match str "method" with
                | "SendStreamingMessage" ->
                    let body =
                      Mock.sse_data (Mock.result_envelope ~id (task "COMPLETED"))
                      ^ ": " ^ padding ^ "\n\n"
                    in
                    Printf.sprintf
                      "HTTP/1.1 200 OK\r\nx-padding: %s\r\ncontent-type: text/event-stream\r\ncontent-length: %d\r\n\r\n%s"
                      (String.make 40_000 'p') (String.length body) body
                | _ ->
                    let body = Mock.result_envelope ~id (Test_http.task_json "t-1" "WORKING") in
                    Printf.sprintf
                      "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: %d\r\n\r\n%s"
                      (String.length body) body
              in
              (* One write, so that reads are not cut at 4 KiB. *)
              Eio.Flow.write flow [ Cstruct.of_string response ];
              serve ()
            in
            try serve () with End_of_file | Eio.Io _ -> ());
        loop ()
      in
      loop ());
  let transport = Transport.pooled ~sw ~clock net in
  let c = create ~clock ~transport (Uri.of_string (Printf.sprintf "http://127.0.0.1:%d/rpc" port)) in
  (match send_streaming_message c (Message.user_text "go") with
   | Ok (Outcome.Completed _) -> ()
   | Ok _ -> Alcotest.fail "expected Completed"
   | Error e -> Alcotest.fail (Error.to_string e));
  Eio.Time.Mono.sleep clock 0.05;
  (match get_task c (Task_id.of_string "t-1") with
   | Ok t -> Alcotest.(check bool) "next response intact" true (Task.state t = Task_state.Working)
   | Error e -> Alcotest.fail (Error.to_string e));
  Alcotest.(check int) "served" 2 !served;
  Alcotest.(check int) "drained and reused" 1 !accepted

let test_active_limit () =
  with_pool ~max_in_flight:1 @@ fun ~clock:_ ~client ~connections ->
  let c = client "/slow" in
  Eio.Fiber.both (fun () -> send c) (fun () -> send c);
  Alcotest.(check int) "serialized requests reuse one connection" 1 (connections ())

let test_idle_limit () =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env and net = Memory_net.create () in
  Eio.Switch.run @@ fun sw ->
  let peers = ref [] in
  let port = Test_http.serve ~sw net (handler ~clock ~peers) in
  let transport = Transport.pooled ~sw ~clock ~max_idle_connections:1 net in
  let client host = create ~clock ~transport
      (Uri.of_string (Printf.sprintf "http://%s:%d/rpc" host port)) in
  let first = client "first.test" and second = client "second.test" in
  send first;
  send second;
  send second;
  send first;
  Alcotest.(check int) "only one origin retained" 3 (List.length !peers)

let test_address_fallback () =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  let resolve port =
    [ `Tcp (Eio.Net.Ipaddr.V4.loopback, port + 1000);
      `Tcp (Eio.Net.Ipaddr.V4.loopback, port) ]
  in
  let net = Memory_net.create ~resolve () in
  Eio.Switch.run @@ fun sw ->
  let peers = ref [] in
  let port = Test_http.serve ~sw net (handler ~clock ~peers) in
  let endpoint = Uri.of_string (Printf.sprintf "http://agent.test:%d/rpc" port) in
  send (create ~clock ~transport:(Transport.direct net) endpoint);
  send (create ~clock ~transport:(Transport.pooled ~sw ~clock net) endpoint);
  Alcotest.(check int) "both transports find reachable address" 2 (List.length !peers)

let tests =
  [ ("keep-alive reuse", `Quick, test_reuse);
    ("connections that are not reused", `Quick, test_not_reused);
    ("stale pooled connection", `Quick, test_stale_connection);
    ("drain a large remainder", `Quick, test_drain_large_remainder);
    ("active connection limit", `Quick, test_active_limit);
    ("total idle connection limit", `Quick, test_idle_limit);
    ("fallback across resolved addresses", `Quick, test_address_fallback) ]
