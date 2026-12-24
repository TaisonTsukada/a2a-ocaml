(** Ways to connect that choose the clock and the HTTP transport for you,
    with HTTPS checked against the system's trusted certificates. All give
    an ordinary {!Client.t}. *)

val with_client :
  ?config:Client.Config.t ->
  ?auth:Client.Auth.t ->
  ?card_auth:Client.Auth.t ->
  ?card_headers:(string * string) list ->
  ?headers:(string * string) list ->
  ?extensions:string list ->
  ?timeout:float ->
  ?stream_idle_timeout:float ->
  ?max_response_size:int ->
  ?reconnect:Client.Reconnect.t ->
  ?protocol_version:Protocol_version.t ->
  ?bindings:Protocol_binding.t list ->
  ?rewrite_endpoint:(Uri.t -> Uri.t) ->
  ?trust_endpoint:(Uri.t -> bool) ->
  string ->
  (Client.t -> ('a, Error.t) result) ->
  ('a, Error.t) result
(** [with_client url f] connects to the agent at [url] (see
    {!Client.connect}) and calls [f] with the client. No knowledge of Eio
    is needed: this runs an event loop until [f] returns, then closes every
    connection. Later operations on an escaped client return [Client_closed].

    Use {!Runtime} for several agents, and {!connect_env} in a program that
    already runs Eio: event loops do not nest. *)

(** Several agents in a program that does not use Eio itself. *)
module Runtime : sig
  type t
  (** An event loop and a connection pool shared by the clients. *)

  val run : (t -> 'a) -> 'a
  (** Run a function in a new event loop, then close every connection.
      Later connections and client operations return [Client_closed]. As
      {!with_client}, not for programs that already run Eio. *)

  val connect :
    ?config:Client.Config.t ->
    ?auth:Client.Auth.t ->
    ?card_auth:Client.Auth.t ->
    ?card_headers:(string * string) list ->
    ?headers:(string * string) list ->
    ?extensions:string list ->
    ?timeout:float ->
    ?stream_idle_timeout:float ->
    ?max_response_size:int ->
    ?reconnect:Client.Reconnect.t ->
    ?protocol_version:Protocol_version.t ->
    ?bindings:Protocol_binding.t list ->
    ?rewrite_endpoint:(Uri.t -> Uri.t) ->
    ?trust_endpoint:(Uri.t -> bool) ->
    t ->
    string ->
    (Client.t, Error.t) result

  val all : t -> (unit -> 'a) list -> 'a list
  (** Run the functions concurrently, e.g. to ask several agents at once,
      and return their results in order. If one raises, the others are
      cancelled and the exception is raised. Raises [Invalid_argument] after
      the runtime scope has ended. *)
end

val connect_env :
  ?sw:Eio.Switch.t ->
  ?config:Client.Config.t ->
  ?auth:Client.Auth.t ->
  ?card_auth:Client.Auth.t ->
  ?card_headers:(string * string) list ->
  ?headers:(string * string) list ->
  ?extensions:string list ->
  ?timeout:float ->
  ?stream_idle_timeout:float ->
  ?max_response_size:int ->
  ?reconnect:Client.Reconnect.t ->
  ?protocol_version:Protocol_version.t ->
  ?bindings:Protocol_binding.t list ->
  ?rewrite_endpoint:(Uri.t -> Uri.t) ->
  ?trust_endpoint:(Uri.t -> bool) ->
  < net : _ Eio.Net.t ; mono_clock : _ Eio.Time.Mono.t ; .. > ->
  string ->
  (Client.t, Error.t) result
(** [connect_env env url] is {!Client.connect} with the clock and network
    of an Eio environment, as [Eio_main.run] provides.

    @param sw keep connections alive between requests, until [sw] finishes
      ({!Transport.pooled}). By default each request opens its own
      ({!Transport.cohttp}). *)

(** The URL must start with [http://] or [https://] and name a host;
    otherwise these functions return [Error (Invalid_url _)]. *)
