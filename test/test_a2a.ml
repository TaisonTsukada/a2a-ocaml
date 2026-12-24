let () =
  Alcotest.run "a2a-client"
    [ ("codec", Test_codec.tests); ("jsonrpc", Test_jsonrpc.tests); ("sse", Test_sse.tests);
      ("client", Test_client.tests); ("lifecycle", Test_lifecycle.tests);
      ("event stream", Test_event_stream.tests); ("operations", Test_operations.tests); ("rest", Test_rest.tests);
      ("reconnect", Test_reconnect.tests); ("pool", Test_pool.tests);
      ("http", Test_http.tests); ("v0.3", Test_v0_3.tests);
      ("safety", Test_safety.tests); ("conversation", Test_conversation.tests);
      ("entry points", Test_entry.tests); ("tls", Test_tls.tests);
      ("properties", Test_properties.tests); ("hardening", Test_hardening.tests) ]
