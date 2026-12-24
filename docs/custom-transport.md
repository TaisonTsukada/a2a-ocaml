# Custom transports

A transport is a function from a request to a response:

```ocaml
type transport = sw:Eio.Switch.t -> Transport.request -> Transport.response
```

Pass one to `connect` or `create` to reuse your own HTTP stack, or to add proxies or tracing. Attach any connection you open to `sw`, and keep the response body readable until `sw` is released. A failure is an exception, which the client returns as a `Transport_error` (available through `Error.cause`). `Eio.Net` errors are classified, others are `Other`. Only report connection or name-resolution failures before sending any part of the request. The request's `retry` field indicates whether the A2A operation is read-only and can be repeated after an ambiguous failure. Custom transports must honor `Never` to avoid duplicate side effects.

```ocaml
let traced (transport : Transport.t) : Transport.t =
 fun ~sw request ->
  let response = transport ~sw request in
  Printf.printf "HTTP %d\n%!" response.status;
  response

let connect_traced env url =
  let transport = traced (Transport.cohttp ~https:Transport.system_tls (Eio.Stdenv.net env)) in
  connect ~clock:(Eio.Stdenv.mono_clock env) ~transport (Uri.of_string url)
```

`Transport.direct` opens a connection per request and tries all resolved addresses. `Transport.cohttp` provides the upstream cohttp client, including its proxy options; `Transport.pooled` [reuses them](production.md#connection-reuse). `~https` wraps connections in TLS. Without it, `https://` URLs fail with a `Transport_error`.

## TLS

`Transport.system_tls` trusts the operating system's certificates. For anything else, write the wrapper with [tls-eio](https://github.com/mirleft/ocaml-tls), here for a private CA:

```ocaml
let private_ca pem : Transport.https =
  Mirage_crypto_rng_unix.use_default ();  (* TLS needs a seeded generator *)
  let cas = Result.get_ok (X509.Certificate.decode_pem_multiple pem) in
  let time () = Some (Ptime_clock.now ()) in
  let authenticator = X509.Authenticator.chain_of_trust ~time cas in
  let config = Result.get_ok (Tls.Config.client ~authenticator ()) in
  fun uri connection ->
    let host = Domain_name.(host_exn (of_string_exn (Option.get (Uri.host uri)))) in
    (Tls_eio.client_of_flow config ~host connection :> Transport.connection)
```

Always pass `~host` (or `~ip`): without it, a trusted certificate of any other site is accepted. The libraries are `tls-eio`, `x509`, `domain-name`, `mirage-crypto-rng.unix` and `ptime.clock.os`.

## Testing code that uses the client

The `a2a-client.testing` library is a scripted agent behind a `Transport.t`. Replies are typed values, encoded in the wire format of the agent's protocol version and binding, so tests need neither a network nor hand-written JSON-RPC or SSE:

```ocaml
module T = A2a_client_testing

let test ~clock ~task ~working endpoint =
  let agent =
    T.agent ~clock (fun req ->
        match T.rpc_method req with
        | Some "SendStreamingMessage" ->
            T.Reply.stream
              [ T.Step.event (Task task); T.Step.event (Status_update working); T.Step.drop ]
        | _ -> T.Reply.error Method_not_found "unexpected")
  in
  let client = create ~clock ~transport:(T.transport agent) endpoint in
  let result = send_streaming_message client (Message.user_text "go") in
  (result, T.requests agent)  (* and what the client sent *)
```

Replies cover results (`send_message_response`, `task`), agent errors (`error`), any HTTP response (`http ~status:500 "boom"`), refused connections (`refuse`) and delays (`after`). Streams are lists of steps: events, in-band errors, raw bytes, pauses, a dropped connection (`drop`) or silence (`hang`). Pass `~protocol` to `T.agent` to answer as a 0.3 or REST agent.
