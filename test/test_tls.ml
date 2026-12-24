module System_tls = A2a_client__System_tls
open A2a_client

(* A CA and a server certificate for the given names, made up on the spot. *)
let get = function Ok v -> v | Error _ -> Alcotest.fail "X.509 setup"

let certificate ~names ~ips =
  let key () = X509.Private_key.generate ~seed:(string_of_int (Hashtbl.hash (names, ips))) `ED25519 in
  let ca_key = X509.Private_key.generate ~seed:"ca" `ED25519 and key = key () in
  (* Written in DER, as the OCaml type of names depends on the version of x509. *)
  let dn cn =
    let tlv tag s = Printf.sprintf "%c%c%s" (Char.chr tag) (Char.chr (String.length s)) s in
    get (X509.Distinguished_name.decode_der
           (tlv 0x30 (tlv 0x31 (tlv 0x30 (tlv 0x06 "\x55\x04\x03" ^ tlv 0x0c cn)))))
  in
  let now = Ptime_clock.now () in
  let valid_from = Option.get (Ptime.sub_span now (Ptime.Span.of_int_s 3600))
  and valid_until = Option.get (Ptime.add_span now (Ptime.Span.of_int_s 3600)) in
  let sign subject subject_key extensions =
    let csr = get (X509.Signing_request.create (dn subject) subject_key) in
    get (X509.Signing_request.sign csr ~valid_from ~valid_until ~extensions ca_key (dn "test CA"))
  in
  let ca =
    sign "test CA" ca_key
      X509.Extension.(
        add Basic_constraints (true, (true, None)) (singleton Key_usage (true, [ `Key_cert_sign ])))
  in
  let san =
    X509.General_name.(
      let m = if names = [] then empty else singleton DNS names in
      if ips = [] then m else add IP (List.map (fun i -> Ipaddr.(to_octets (of_string_exn i))) ips) m)
  in
  let cert =
    sign "server" key
      X509.Extension.(
        add Subject_alt_name (false, san) (singleton Basic_constraints (true, (false, None))))
  in
  (ca, `Single ([ cert ], key))

let trusting ca () = X509.Authenticator.chain_of_trust ~time:(fun () -> Some (Ptime_clock.now ())) [ ca ]

(* [f ~accepted client], with a client of [https://host:port], a server with
   that certificate. It closes each connection after one response, without
   announcing it. *)
let with_client ?(authenticator = trusting) ?(pooled = false) ~names ?(ips = []) host f =
  Mirage_crypto_rng_unix.use_default ();
  let ca, certificates = certificate ~names ~ips in
  let server = get (Tls.Config.server ~certificates ()) in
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
            try
              let flow = Tls_eio.server_of_flow server flow in
              let request = Test_pool.read_request flow in
              let id = Yojson.Safe.Util.(to_string (member "id" request)) in
              let task = Test_http.task_json "t-1" "COMPLETED" in
              let result = if Yojson.Safe.Util.(to_string (member "method" request)) = "GetTask"
                then task else `Assoc [ ("task", task) ] in
              let body = Mock.result_envelope ~id result
              in
              Eio.Flow.copy_string
                (Printf.sprintf
                   "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: %d\r\n\r\n%s"
                   (String.length body) body)
                flow
            with End_of_file | Eio.Io _ | Tls_eio.Tls_alert _ | Tls_eio.Tls_failure _ -> ());
        loop ()
      in
      loop ());
  let https = System_tls.wrap ~authenticator:(authenticator ca) () in
  let transport =
    if pooled then Transport.pooled ~https ~sw ~clock net else Transport.cohttp ~https net
  in
  let client = create ~clock ~transport ~timeout:5. (Uri.of_string (Printf.sprintf "https://%s:%d/rpc" host port)) in
  f ~accepted client

let request ?authenticator ~names ?ips host =
  with_client ?authenticator ~names ?ips host (fun ~accepted:_ client -> send_text client "hi")

let accepted name r = ignore (Test_client.ok name r)

let refused name r =
  Test_client.expect_error name (function Error.Transport_error _ -> true | _ -> false) r

let test_verification () =
  accepted "trusted, right name" (request ~names:[ "agent.test" ] "agent.test");
  refused "wrong name" (request ~names:[ "other.test" ] "agent.test");
  refused "untrusted CA"
    (request ~names:[ "agent.test" ] "agent.test" ~authenticator:(fun _ () ->
         X509.Authenticator.chain_of_trust ~time:(fun () -> Some (Ptime_clock.now ())) []));
  accepted "IP address" (request ~names:[] ~ips:[ "127.0.0.1" ] "127.0.0.1");
  refused "wrong IP address" (request ~names:[] ~ips:[ "127.0.0.2" ] "127.0.0.1");
  refused "a name is not an IP address" (request ~names:[ "agent.test" ] "127.0.0.1")

(* The transport of the entry points: keep-alive over TLS. *)
let test_pooled () =
  with_client ~pooled:true ~names:[ "agent.test" ] "agent.test" @@ fun ~accepted:connections client ->
  accepted "first" (send_text client "one");
  accepted "second, after the server closed the connection" (get_task client (Task_id.of_string "t-1"));
  Alcotest.(check int) "retried on a new connection" 2 !connections

let test_setup_failure () =
  match
    request ~names:[ "agent.test" ] "agent.test" ~authenticator:(fun _ () -> failwith "TLS: no certificates") |> Result.map_error Error.cause
  with
  | Error (Error.Transport_error { message; _ }) ->
      Alcotest.(check bool) "explained" true (Test_codec.contains ~sub:"no certificates" message)
  | _ -> Alcotest.fail "expected Transport_error"

let test_lazy () =
  let loaded = ref 0 in
  let https =
    System_tls.wrap () ~authenticator:(fun () -> incr loaded; X509.Authenticator.chain_of_trust ~time:(fun () -> None) [])
  in
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env and net = Memory_net.create () in
  Eio.Switch.run @@ fun sw ->
  let port = Test_http.serve ~sw net (Test_http.handler ~clock) in
  let send scheme =
    send_text
      (create ~clock ~timeout:0.2 ~transport:(Transport.cohttp ~https net)
         (Uri.of_string (Printf.sprintf "%s://127.0.0.1:%d/rpc" scheme port)))
      "hi"
  in
  ignore (Test_client.ok "http" (send "http"));
  Alcotest.(check int) "not loaded for http" 0 !loaded;
  ignore (send "https");
  ignore (send "https");
  Alcotest.(check int) "loaded once" 1 !loaded

let tests =
  [ ("certificates are verified", `Quick, test_verification);
    ("pooled connections", `Quick, test_pooled);
    ("setup failure", `Quick, test_setup_failure); ("set up on first use", `Quick, test_lazy) ]
