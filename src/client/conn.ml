(* Shared by every operation: the client record, request building and
   one unary HTTP exchange. *)

open Types

let src = Logs.Src.create "a2a-client" ~doc:"A2A protocol client"

module Log = (val Logs.src_log src : Logs.LOG)

let ( let* ) = Result.bind

module Auth = struct
  type t = Static of (string * string) list | Dynamic of (unit -> (string * string) list)

  let none = Static []
  let headers hs = Static hs
  let header name value = Static [ (name, value) ]
  let bearer token = header "Authorization" ("Bearer " ^ token)
  let dynamic f = Dynamic f
  let get = function Static hs -> hs | Dynamic f -> f ()
end

module Reconnect = struct
  type t = {
    max_attempts : int;
    max_total_attempts : int;
    max_elapsed : float;
    delay : float;
    max_delay : float;
    backoff : float;
  }

  let none =
    { max_attempts = 0; max_total_attempts = 0; max_elapsed = 0.; delay = 1.0;
      max_delay = 30.0; backoff = 2.0 }

  let make ?(max_attempts = 5) ?(max_total_attempts = 50) ?(max_elapsed = 3600.) ?(delay = 1.0)
      ?(max_delay = 30.0) ?(backoff = 2.0) () =
    if max_attempts < 0 || not (Float.is_finite delay) || delay < 0.
       || not (Float.is_finite max_delay) || max_delay < 0.
       || not (Float.is_finite backoff) || backoff < 1. then
      invalid_arg "Reconnect.make: need max_attempts >= 0, delay >= 0, max_delay >= 0 and backoff >= 1";
    if max_total_attempts < 0 || Float.is_nan max_elapsed || max_elapsed < 0. then
      invalid_arg "Reconnect.make: need max_total_attempts >= 0 and max_elapsed >= 0";
    { max_attempts; max_total_attempts; max_elapsed; delay; max_delay; backoff }
end

module Poll = struct
  type t = { interval : float; max_interval : float; backoff : float }

  let make ?(interval = 1.0) ?(max_interval = 10.0) ?(backoff = 1.5) () =
    if not (Float.is_finite interval) || interval <= 0.
       || not (Float.is_finite max_interval) || max_interval <= 0.
       || not (Float.is_finite backoff) || backoff < 1. then
      invalid_arg "Poll.make: need positive interval and max_interval, and backoff >= 1";
    { interval; max_interval; backoff }

  let default = make ()
end

module Config = struct
  type t = {
    timeout : float;
    stream_idle_timeout : float option;
    max_response_size : int;
    max_stream_bytes : int;
    reconnect : Reconnect.t;
  }

  let make ?(timeout = 30.) ?stream_idle_timeout ?(max_response_size = 16 * 1024 * 1024)
      ?(max_stream_bytes = 64 * 1024 * 1024) ?(reconnect = Reconnect.none) () =
    let valid_timeout x = not (Float.is_nan x) && x > 0. in
    if not (valid_timeout timeout) ||
       not (Option.fold ~none:true ~some:valid_timeout stream_idle_timeout) then
      invalid_arg "Config.make: timeouts must be positive";
    if max_response_size <= 0 || max_stream_bytes <= 0 then
      invalid_arg "Config.make: size limits must be positive";
    { timeout; stream_idle_timeout; max_response_size; max_stream_bytes; reconnect }

  let default = make ()

  let resolve ?(config = default) ?timeout ?stream_idle_timeout ?max_response_size ?reconnect () =
    make ~timeout:(Option.value timeout ~default:config.timeout)
      ?stream_idle_timeout:(match stream_idle_timeout with Some _ -> stream_idle_timeout | None -> config.stream_idle_timeout)
      ~max_response_size:(Option.value max_response_size ~default:config.max_response_size)
      ~max_stream_bytes:config.max_stream_bytes
      ~reconnect:(Option.value reconnect ~default:config.reconnect) ()
end

let ensure_scope = function
  | Some sw -> (
      match Eio.Switch.get_error sw with
      | None -> Ok ()
      | Some (Eio.Cancel.Cancelled _ as e) -> raise e
      | Some _ -> Error Error.Client_closed)
  | None -> Ok ()

type t = {
  transport : Transport.t;
  scope : Eio.Switch.t option;
  clock : Eio.Time.Mono.ty Eio.Resource.t;
  endpoint : Uri.t;
  tenant : string option;
  auth : Auth.t;
  headers : (string * string) list;
  extensions : string list;
  config : Config.t;
  card : Agent_card.t option;
  wire : Wire.t;
}

let default_timeout = Config.default.timeout
let default_max_response_size = Config.default.max_response_size

let create ?scope ?config ?(auth = Auth.none) ?(headers = []) ?tenant ?(extensions = [])
    ?timeout ?stream_idle_timeout ?max_response_size ?reconnect ?card
    ?(protocol = Protocol.default) ~clock ~transport endpoint =
  let config = Config.resolve ?config ?timeout ?stream_idle_timeout ?max_response_size ?reconnect () in
  { transport; scope; clock = (clock :> Eio.Time.Mono.ty Eio.Resource.t); endpoint;
    tenant; auth; headers; extensions; config; card; wire = Wire.make protocol }

let validate_url uri =
  match (Uri.scheme uri, Uri.host uri) with
  | Some ("http" | "https"), Some host when host <> "" -> Ok ()
  | _ -> Error (Error.Invalid_url "expected an HTTP(S) URL with a host")

let ensure_open t =
  let* () = ensure_scope t.scope in
  validate_url t.endpoint

let endpoint t = t.endpoint
let agent_card t = t.card
let with_agent_card t card = { t with card = Some card }
let with_headers t headers = { t with headers = t.headers @ headers }
let protocol t = t.wire.protocol
let version t = Protocol.version (protocol t)
let binding t = Protocol.binding (protocol t)

let redact_uri u = Error.origin u

(* cohttp-eio (6.x, Client) reports these two with [Failure] and no
   other way to tell them apart; [Transport.pooled] reuses the first.
   Eio < 1.4 returns no address instead of raising
   [Address_lookup_failed]. *)
let cohttp_unresolved = "failed to resolve hostname"
let cohttp_closed = "connection closed by peer"

let classify : exn -> Error.Transport_failure.t = function
  | Eio.Io (Eio.Net.E (Connection_failure _), _) -> Connect_failed
  | Eio.Io (Eio.Net.E (Address_lookup_failed _), _) -> Name_resolution_failed
  | Failure m when m = cohttp_unresolved -> Name_resolution_failed
  | Eio.Io (Eio.Net.E (Connection_reset _), _) | End_of_file -> Connection_lost
  | Failure m when m = cohttp_closed -> Connection_lost
  | _ -> Other

let guard ?(after_send = false) what f =
  match f () with
  | v -> Ok v
  | exception (Eio.Cancel.Cancelled _ as e) -> raise e
  | exception e ->
      let failure = match classify e with
        | (Connect_failed | Name_resolution_failed) when after_send -> Error.Transport_failure.Other
        | failure -> failure
      in
      Error (Error.Transport_error
        { failure; message = what ^ ": " ^ Printexc.to_string e; exn = e })

let with_timeout clock secs what f =
  match secs with
  | None -> f ()
  | Some s when s = Float.infinity -> f ()
  | Some s -> (
      match Eio.Time.Timeout.run (Eio.Time.Timeout.seconds clock s) (fun () -> Ok (f ())) with
      | Ok r -> r
      | Error `Timeout -> Error (Error.Timeout (Printf.sprintf "%s (%gs)" what s)))

(* At least half of cohttp's largest body chunk (32 KiB). cohttp-eio
   6.3.0's body reader copies from the start of a chunk instead of the
   current position when a read starts inside a chunk and does not reach
   its end; with this size, only a chunk's first read can stop short. *)
let read_buffer_size = 16 * 1024

let read_all ~limit (body : Eio.Flow.source_ty Eio.Resource.t) =
  let buf = Buffer.create 4096 in
  let cs = Cstruct.create read_buffer_size in
  let rec loop () =
    match Eio.Flow.single_read body cs with
    | n ->
        if Buffer.length buf + n > limit then
          Error (Error.Invalid_response (Printf.sprintf "response body exceeds %d bytes" limit))
        else begin
          Buffer.add_string buf (Cstruct.to_string ~len:n cs);
          loop ()
        end
    | exception End_of_file -> Ok (Buffer.contents buf)
  in
  Result.join (guard ~after_send:true "reading response body" loop)

let excerpt_limit = 1024
let error_body_limit = 64 * 1024

let excerpt (resp : Transport.response) =
  let cs = Cstruct.create excerpt_limit in
  match Eio.Flow.single_read resp.body cs with
  | n -> Cstruct.to_string ~len:n cs
  | exception (Eio.Cancel.Cancelled _ as e) -> raise e
  | exception _ -> ""

let http_error ?error_of_body (resp : Transport.response) =
  let fallback body = Error.Http_error { status = resp.status; body } in
  match error_of_body with
  | None -> fallback (excerpt resp)
  | Some parse -> (
      match read_all ~limit:error_body_limit resp.body with
      | Error _ -> fallback ""
      | Ok body -> (
          match parse body with
          | Some e -> e
          | None ->
              fallback
                (if String.length body > excerpt_limit then String.sub body 0 excerpt_limit
                 else body)))

let is_success status = status >= 200 && status < 300

let send ?error_of_body (transport : Transport.t) ~sw what req =
  let* resp = guard what (fun () -> transport ~sw req) in
  if is_success resp.status then Ok resp else Error (http_error ?error_of_body resp)

let strip_trailing_slash path =
  if String.ends_with ~suffix:"/" path then String.sub path 0 (String.length path - 1) else path

let auth_headers auth =
  match Auth.get auth with
  | headers -> Ok headers
  | exception (Eio.Cancel.Cancelled _ as e) -> raise e
  | exception e -> Error (Error.Authentication_failed e)

let request_headers t ~accept (r : _ Op.request) =
  let extensions =
    match t.extensions with
    | [] -> []
    | l ->
        let v = String.concat "," l in
        List.map (fun name -> (name, v)) t.wire.extension_headers
  in
  let* auth = auth_headers t.auth in
  Ok ((match r.body with Some _ -> [ ("Content-Type", r.content_type) ] | None -> [])
  @ [ ("Accept", accept); ("A2A-Version", Protocol_version.to_string (version t)) ]
  @ extensions @ t.headers @ auth)

let http_request t (r : _ Op.request) ~accept ~extra_headers =
  let uri =
    if r.path = "" then t.endpoint
    else Uri.with_path t.endpoint (strip_trailing_slash (Uri.path t.endpoint) ^ r.path)
  in
  let uri = if r.query = [] then uri else Uri.add_query_params' uri r.query in
  let* headers = request_headers t ~accept r in
  Ok { Transport.meth = r.meth; retry = r.retry; uri;
    headers = headers @ extra_headers; body = r.body }

let request_id (r : _ Op.request) = Option.value r.id ~default:"-"

let call t (op : _ Op.t) req =
  let* () = ensure_open t in
  let r = op.prepare req in
  let id = request_id r in
  Log.debug (fun m -> m "%s -> %s (id %s)" op.name (redact_uri t.endpoint) id);
  let result =
    with_timeout t.clock (Some t.config.timeout) op.name @@ fun () ->
    Eio.Switch.run @@ fun sw ->
    let* req = http_request t r ~accept:r.accept ~extra_headers:[] in
    let* resp = send ?error_of_body:r.error_of_body t.transport ~sw "sending request" req in
    let* body = read_all ~limit:t.config.max_response_size resp.body in
    r.decode body
  in
  (match result with
   | Ok _ -> Log.debug (fun m -> m "%s <- ok (id %s)" op.name id)
   | Error e -> Log.info (fun m -> m "%s failed (id %s): %a" op.name id Error.pp_safe e));
  result

let optional t what op =
  let* () = ensure_open t in
  match op with
  | Some op -> Ok op
  | None ->
      Error
        (Error.Unsupported_capability
           (Printf.sprintf "%s is not part of protocol %s" what
              (Protocol_version.to_string (version t))))

let require_capability t what declared =
  let* () = ensure_open t in
  match t.card with
  | Some card when not (declared card) ->
      Error (Error.Unsupported_capability (Printf.sprintf "the Agent Card does not declare %s" what))
  | _ -> Ok ()

let with_tenant t = function Some _ as x -> x | None -> t.tenant


let get_task t ?tenant ?history_length id =
  let* task = call t t.wire.get_task { Get_task_request.tenant = with_tenant t tenant; id; history_length } in
  if Task_id.equal id task.Task.id then Ok task
  else Error (Error.Invalid_response "GetTask returned a different task id")
