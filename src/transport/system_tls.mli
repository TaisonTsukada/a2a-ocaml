(** TLS client with the system's trusted certificates. Internal; see
    {!Transport.system_tls}. *)

type connection = [ Eio.Flow.two_way_ty | Eio.Resource.close_ty ] Eio.Resource.t

val wrap : authenticator:(unit -> X509.Authenticator.t) -> unit -> Uri.t -> connection -> connection
(** [wrap ~authenticator ()] sets TLS up at the first connection and keeps
    the result. The server's certificate must be valid for the URL's host
    name or IP address. Safe to use from several domains. *)

val system : Uri.t -> connection -> connection
