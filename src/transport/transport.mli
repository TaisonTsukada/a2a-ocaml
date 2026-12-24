(** HTTP transport: how the client exchanges one request for one
    response. Supply your own to add proxies, tracing or test doubles. *)

type meth = [ `GET | `POST | `DELETE ]

type retry = Never | Read_only
(** Whether an exchange can be repeated after an ambiguous failure. The
    operation, rather than the HTTP method, determines this policy. *)

type request = {
  meth : meth;
  retry : retry;
  uri : Uri.t;
  headers : (string * string) list;
  body : string option;
}

type response = {
  status : int;
  headers : (string * string) list;
  body : Eio.Flow.source_ty Eio.Resource.t;
}

type t = sw:Eio.Switch.t -> request -> response
(** The response body must stay readable until [sw] is released, and the
    connection must be released with it. *)

val header : string -> (string * string) list -> string option
(** Case-insensitive lookup. *)

val media_type : (string * string) list -> string option
(** The [Content-Type] without parameters, lowercased. *)

type connection = [ Eio.Flow.two_way_ty | Eio.Resource.close_ty ] Eio.Resource.t

type https = Uri.t -> connection -> connection
(** Wraps a TCP connection in TLS for the given URL. *)

val system_tls : https
(** TLS with the operating system's trusted certificates. The server's
    certificate must be valid for the URL's host. The certificates are
    loaded, and the random number generator seeded unless the application
    has done so, at the first connection. For anything else (client
    certificates, a private CA) write your own with [tls-eio]. *)

val cohttp : ?https:https -> _ Eio.Net.t -> t
(** Without [https], [https://] URLs fail. A new connection per request, closed when the request's switch is
    released. Honours [Cohttp_eio.Client.set_proxies]. *)

val direct : ?https:https -> _ Eio.Net.t -> t
(** A new connection per request, trying all resolved TCP addresses before
    giving up. TLS failures and failures after request transmission never
    cause a new connection attempt. Uses the endpoint directly, without proxies. *)

val pooled :
  ?https:https ->
  ?max_idle_per_host:int ->
  ?idle_timeout:float ->
  ?max_idle_connections:int ->
  ?max_in_flight:int ->
  sw:Eio.Switch.t ->
  clock:_ Eio.Time.Mono.t ->
  _ Eio.Net.t ->
  t
(** HTTP/1.1 keep-alive: a connection whose response was read to the end
    goes back to an idle pool when the request's switch is released, and
    is reused by the next request to the same scheme, host and port. A
    response that was not read to the end (a finished stream the server
    has not closed yet, cancellation, an error) is drained in the
    background for up to 0.1 s; if it does not end by then, its
    connection is closed instead.

    Connections belong to [sw], the pool's lifetime; they are all closed
    when it is released. Each request still holds its connection only
    until its own switch is released, so streams and concurrent requests
    each get their own connection.

    @param max_idle_per_host idle connections kept per host. Default 8.
    @param idle_timeout seconds an idle connection is kept. Default 30.
      Expired connections are closed at the next request.
    @param max_idle_connections total idle connections across origins. Default 64.
    @param max_in_flight concurrent requests. Default 64. Additional
      requests wait for a slot within their existing timeout. At most
      this many abandoned bodies may be draining in the background.

    A [Read_only] request that fails on a reused connection is retried once
    on a new connection. [Never] requests are never repeated after an
    ambiguous failure. Proxies are
    not supported. *)
