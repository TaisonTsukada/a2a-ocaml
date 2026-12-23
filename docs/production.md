# Running in production

The arguments below are accepted by `with_client`, `Runtime.connect`, `connect_env` and `connect`:

```ocaml
let production token url f =
  with_client url f
    ~auth:(Auth.bearer token)                    (* or Auth.header "X-API-Key" key, Auth.dynamic f *)
    ~headers:[ ("X-Request-Source", "my-service") ]
    ~extensions:[ "https://example.com/ext/v1" ]  (* sent as A2A-Extensions *)
    ~timeout:30.                                 (* unary calls and stream headers; default 30 s *)
    ~stream_idle_timeout:120.                    (* max silence on a stream; default none *)
    ~max_response_size:(16 * 1024 * 1024)        (* per body or SSE event; default 16 MiB *)
    ~reconnect:(Reconnect.make ~max_total_attempts:50 ())  (* default Reconnect.none *)
```

- `with_headers client hs` is the same client sending `hs` as well, e.g. a user id or `traceparent` per incoming request. It allocates nothing but a record and keeps the client's Agent Card and protocol.
- For `Reconnect`, see [resuming broken streams](streaming.md#resuming-broken-streams).

## Credentials

`Auth.dynamic` runs before every request, so it can refresh OAuth tokens.

An Agent Card says where the agent's endpoint is. If that is another origin (scheme, host or port) than the URL you connected to, whoever controls the card would receive your credentials, so connecting fails with `Untrusted_endpoint`. Allow the origins you expect:

```ocaml
let trusting token url f =
  with_client url f ~auth:(Auth.bearer token)
    ~trust_endpoint:(fun endpoint ->
      Uri.scheme endpoint = Some "https" && Uri.host endpoint = Some "api.example.com")
```

- Credentials are `auth`, and `headers` named `Authorization`, `Proxy-Authorization`, `Cookie` or `X-API-Key`. Pass any other secret as `auth`, not in `headers`.
- Without credentials, any endpoint is accepted. `with_headers` does not check again: it sends its headers to `endpoint client`, wherever that is. Give credentials when you connect, or, if they differ per request, look at `endpoint client` before adding them.
- `~card_auth` sets other credentials for fetching the card, e.g. `~card_auth:Auth.none` for a public one.
- `create` and `of_agent_card` do no such check: there you decide on the endpoint or the card.

### An endpoint that is not reachable

An agent in a container often builds its card from its bind address (`http://127.0.0.1:8080/a2a`). `~rewrite_endpoint` maps that URL to the one to use, before the check above; `rebase_endpoint ~onto` keeps its path and takes the scheme, host and port of the address you reached the card at:

```ocaml
let in_cluster f =
  let url = "http://agent.default.svc:8080" in
  with_client url f ~rewrite_endpoint:(rebase_endpoint ~onto:(Uri.of_string url))
```

## HTTPS

`with_client`, `Runtime.connect` and `connect_env` check the server's certificate against the operating system's trusted certificates, and that it is valid for the host. The certificates are loaded at the first `https://` connection; a failure to load them is a `Transport_error`. `SSL_CERT_FILE` replaces the system's certificates. For a private CA or client certificates, [bring your own TLS](custom-transport.md#tls).

## Connection reuse

`with_client`, `Runtime` and `connect_env ~sw` keep connections open between requests (HTTP/1.1 keep-alive) with `Transport.pooled`. `connect_env` without `~sw` opens one per request.

- **Lifetime:** connections belong to `sw`, typically your application's switch, and are all closed when it finishes. Each request still holds its connection only for its own duration, so concurrent requests and open streams each use their own.
- **Reuse:** a connection goes back to the pool once its response has been read to the end. A response left unfinished (a stream whose server has not closed it yet, cancellation, an error) is drained in the background for up to 0.1 s, without delaying the caller; if it does not end, the connection is closed.
- **Expiry:** idle connections older than `idle_timeout` are closed at the next request.
- **Limits:** `~max_idle_per_host` (default 8) idle connections per scheme, host and port, each kept for `~idle_timeout` seconds (default 30).
- **Stale connections:** a request that fails on a reused connection (the server may have closed it in the meantime) is retried once on a new one.
- Proxies (`Cohttp_eio.Client.set_proxies`) apply to `Transport.cohttp` only.

## Embedding in an existing service

- `A2a_client.t` is immutable. Create it once at startup with `connect_env ~sw` and share it across request handlers.
- Each call runs inside its own `Switch`. When a handler's fiber is cancelled (for example, because its client disconnected), the A2A call is cancelled too and its connection is released (closed, never returned to a pool).

## Logging

The library logs to the `Logs` source `A2a_client.src` (named `"a2a-client"`). Log lines contain method names, request and task ids, URLs without userinfo or query, and the kind of errors ([`Error.pp_safe`](error-handling.md#showing-and-logging-errors)). They never contain headers, credentials, message bodies or texts the agent sent.
