# Running in production

The arguments below are accepted by `with_client`, `Runtime.connect`, `connect_env` and `connect`:

```ocaml
let production token url f =
  let config = Config.make
      ~timeout:30.
      ~stream_idle_timeout:120.
      ~max_response_size:(16 * 1024 * 1024)
      ~max_stream_bytes:(64 * 1024 * 1024)
      ~reconnect:(Reconnect.make ()) () in
  with_client url f ~config
    ~auth:(Auth.bearer token)
    ~headers:[ ("X-Request-Source", "my-service") ]
    ~extensions:[ "https://example.com/ext/v1" ]
```

- `with_headers client hs` is the same client sending `hs` as well, e.g. a user id or `traceparent` per incoming request. It allocates nothing but a record and keeps the client's Agent Card and protocol.
- For `Reconnect`, see [resuming broken streams](streaming.md#resuming-broken-streams).

## Credentials

`Auth.dynamic` runs before every request, so it can refresh OAuth tokens.

An Agent Card says where the agent's endpoint is. If that is another origin (scheme, host or port) than the URL you connected to, discovery fails with `Untrusted_endpoint` even without credentials. Allow the origins you expect:

```ocaml
let trusting token url f =
  with_client url f ~auth:(Auth.bearer token)
    ~trust_endpoint:(fun endpoint ->
      Uri.scheme endpoint = Some "https" && Uri.host endpoint = Some "api.example.com")
```

- Use `auth` for credentials, including custom secret headers, and `headers` for other request headers. The endpoint is fixed after discovery, so adding headers later cannot change where they go.
- `~card_auth` and `~card_headers` set credentials and headers for discovery. By default they use `auth` and `headers`. Use `~card_auth:Auth.none ~card_headers:[]` for public discovery when the service itself requires credentials.
- `create` and `of_agent_card` take an endpoint or card you have chosen. Ensure you trust it before constructing the client.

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
- **Limits:** `Transport.pooled` defaults to 8 idle connections per origin, 64 total idle connections, and 64 concurrent requests. Additional requests wait within their timeout. At most 64 abandoned bodies can drain in the background; excess ones are closed. Idle connections expire after 30 seconds.
- **Stale connections:** read-only operations can retry once on a new connection. Updates, including sending messages, are never repeated after an ambiguous failure.
- Direct transports used by the entry points try all resolved TCP addresses before giving up. To use proxies configured through `Cohttp_eio.Client.set_proxies`, explicitly select `Transport.cohttp` with the low-level `connect` API.

## Embedding in an existing service

- `A2a_client.t` is immutable. Create it once at startup with `connect_env ~sw` and share it across request handlers.
- Each call runs inside its own `Switch`. When a handler's fiber is cancelled (for example, because its client disconnected), the A2A call is cancelled too and its connection is released (closed, never returned to a pool).

## Logging

The library logs to the `Logs` source `A2a_client.src` (named `"a2a-client"`). Log lines contain method names, SDK-generated request ids, origins (scheme, host and port), and the kind of errors ([`Error.pp_safe`](error-handling.md#showing-and-logging-errors)). They never contain headers, credentials, message bodies or texts the agent sent.
