open A2a_client
open Test_client

let secret = "SECRET-FROM-AGENT"

let with_logs f =
  let buf = Buffer.create 1024 in
  let ppf = Format.formatter_of_buffer buf in
  let old_reporter = Logs.reporter () and old_level = Logs.Src.level A2a_client.src in
  Logs.set_reporter (Logs.format_reporter ~app:ppf ~dst:ppf ());
  Logs.Src.set_level A2a_client.src (Some Logs.Debug);
  Fun.protect f ~finally:(fun () ->
      Logs.set_reporter old_reporter;
      Logs.Src.set_level A2a_client.src old_level);
  Format.pp_print_flush ppf ();
  Buffer.contents buf

let check_logs name ~mentions f =
  let logs = with_logs f in
  if not (Test_codec.contains ~sub:mentions logs) then
    Alcotest.failf "%s: log does not mention %S:\n%s" name mentions logs;
  if Test_codec.contains ~sub:secret logs then Alcotest.failf "%s: log leaked:\n%s" name logs

let test_agent_text_not_logged () =
  let unary name ~mentions reply =
    check_logs name ~mentions (fun () ->
        run @@ fun clock ->
        let transport, _ = Mock.transport ~clock reply in
        match send_text (create ~clock ~transport endpoint) "hello" with
        | Ok _ -> Alcotest.failf "%s: expected an error" name
        | Error e ->
            Alcotest.(check bool) (name ^ ": the caller still sees it") true
              (Test_codec.contains ~sub:secret (Error.to_string e)))
  in
  unary "HTTP body" ~mentions:"HTTP 500" (fun _ -> Mock.reply ~status:500 [ Mock.Chunk secret ]);
  unary "RPC message" ~mentions:"-32603" (fun req ->
      Mock.json_reply (Mock.error_envelope ~id:(`String (Mock.request_id req)) (-32603) secret));
  unary "invalid response" ~mentions:"invalid response" (fun req ->
      Mock.json_reply
        (Mock.result_envelope ~id:(Mock.request_id req)
           (`Assoc [ ("task", `Assoc [ ("id", `String "t"); ("status", `Assoc [ ("state", `String secret) ]) ]) ])));
  unary "transport message" ~mentions:"transport error" (fun _ -> failwith secret)

let test_stream_text_not_logged () =
  check_logs "stream" ~mentions:"reconnecting" (fun () ->
      run @@ fun clock ->
      let transport, _ =
        Mock.transport ~clock (fun req ->
            Mock.sse_reply
              [ Mock.Chunk ("event: " ^ secret ^ "\ndata: x\n\n");
                Mock.Chunk
                  (Mock.sse_data
                     (Mock.result_envelope ~id:(Mock.request_id req)
                        (`Assoc [ ("task", task_json "t-1" "WORKING") ])));
                Mock.Raise (Failure secret) ])
      in
      let reconnect = Reconnect.make ~max_total_attempts:1 () in
      ignore (send_streaming_message (create ~clock ~transport ~reconnect endpoint) (Message.user_text "x")))

let card_for url =
  Printf.sprintf
    {|{"name":"a","supportedInterfaces":[{"url":%S,"protocolBinding":"JSONRPC","protocolVersion":"1.0"}]}|} url

let test_origin () =
  let base = "https://agent.test/" in
  let attempt ?auth ?card_auth ?headers ?rewrite_endpoint ?trust_endpoint endpoint =
    run @@ fun clock ->
    let transport, rec_ = Mock.transport ~clock (fun _ -> Mock.json_reply (card_for endpoint)) in
    let r =
      connect ?auth ?card_auth ?headers ?rewrite_endpoint ?trust_endpoint ~clock ~transport
        (Uri.of_string base)
    in
    (r, List.hd rec_.requests)
  in
  let allowed name (r, _) = ignore (ok name r)
  and refused name (r, _) =
    expect_error name (function Error.Untrusted_endpoint _ -> true | _ -> false) r
  in
  let auth = Auth.bearer "tok" and other = "https://evil.test/rpc" in
  allowed "same origin" (attempt ~auth "https://agent.test/rpc");
  allowed "explicit default port, host case" (attempt ~auth "https://AGENT.test:443/rpc");
  refused "other host" (attempt ~auth other);
  refused "subdomain" (attempt ~auth "https://api.agent.test/rpc");
  refused "other port" (attempt ~auth "https://agent.test:8443/rpc");
  refused "downgrade to http" (attempt ~auth "http://agent.test/rpc");
  refused "downgrade on the same port" (attempt ~auth "http://agent.test:443/rpc");
  refused "without authentication" (attempt other);
  refused "ordinary header" (attempt ~headers:[ ("X-Source", "svc") ] other);
  refused "Authorization header" (attempt ~headers:[ ("AUTHORIZATION", "Basic x") ] other);
  refused "cookie" (attempt ~headers:[ ("cookie", "s=1") ] other);
  refused "dynamic auth" (attempt ~auth:(Auth.dynamic (fun () -> [])) other);
  allowed "trusted" (attempt ~auth ~trust_endpoint:(fun u -> Uri.host u = Some "evil.test") other);
  allowed "judged after rewrite_endpoint"
    (attempt ~auth ~rewrite_endpoint:(rebase_endpoint ~onto:(Uri.of_string base)) other);
  let r, req = attempt ~auth ~card_auth:Auth.none "https://agent.test/rpc" in
  ignore (ok "card_auth" r);
  Alcotest.(check (option string)) "card fetched without auth" None (header "authorization" req);
  let _, req = attempt ~auth "https://agent.test/rpc" in
  Alcotest.(check (option string)) "auth by default" (Some "Bearer tok") (header "authorization" req)

let test_header_scopes_and_log_origin () =
  check_logs "origin and identifiers" ~mentions:"agent.test" (fun () ->
      run @@ fun clock ->
      let transport, recorder = Mock.transport ~clock (fun req ->
          match req.meth with
          | `GET -> Mock.json_reply (card_for ("https://agent.test/" ^ secret))
          | _ -> Mock.json_reply
              (Mock.result_envelope ~id:(Mock.request_id req)
                 (`Assoc [ ("task", task_json secret "COMPLETED") ]))) in
      let client = ok "connect"
          (connect ~clock ~transport ~card_auth:(Auth.bearer "card-token")
             ~card_headers:[ ("X-Card", "card-value") ]
             ~auth:(Auth.bearer "agent-token") ~headers:[ ("X-Agent", "agent-value") ]
             (Uri.of_string ("https://agent.test/" ^ secret ^ "?q=" ^ secret))) in
      ignore (ok "send" (send_text client "hi"));
      match List.rev recorder.requests with
      | [ card; send ] ->
          Alcotest.(check (option string)) "card authorization" (Some "Bearer card-token") (header "authorization" card);
          Alcotest.(check (option string)) "agent authorization" (Some "Bearer agent-token") (header "authorization" send);
          Alcotest.(check (option string)) "no agent header on card" None (header "x-agent" card);
          Alcotest.(check (option string)) "no card header on agent" None (header "x-card" send)
      | _ -> Alcotest.fail "expected discovery and sending")

let tests =
  [ ("agent texts are not logged", `Quick, test_agent_text_not_logged);
    ("agent texts are not logged (streams)", `Quick, test_stream_text_not_logged);
    ("credentials stay on their origin", `Quick, test_origin);
    ("header scopes and origin-only logging", `Quick, test_header_scopes_and_log_origin) ]
