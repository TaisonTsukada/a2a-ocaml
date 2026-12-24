type meth = [ `GET | `POST | `DELETE ]

type retry = Never | Read_only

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

let header name (headers : (string * string) list) =
  let name = String.lowercase_ascii name in
  List.find_map
    (fun (k, v) -> if String.lowercase_ascii k = name then Some v else None)
    headers

let media_type headers =
  match header "content-type" headers with
  | None -> None
  | Some v ->
      let v = match String.index_opt v ';' with Some i -> String.sub v 0 i | None -> v in
      Some (String.lowercase_ascii (String.trim v))

type connection = [ Eio.Flow.two_way_ty | Eio.Resource.close_ty ] Eio.Resource.t
type https = Uri.t -> connection -> connection

let system_tls = System_tls.system

let no_tls name =
  failwith ("https:// URL but no TLS wrapper configured (pass ~https, e.g. Transport.system_tls, to Transport." ^ name ^ ")")

let call client ~sw (req : request) =
  let headers = Cohttp.Header.of_list req.headers in
  let body = Option.map Cohttp_eio.Body.of_string req.body in
  Cohttp_eio.Client.call client ~sw ~headers ?body (req.meth :> Http.Method.t) req.uri

let response resp body =
  { status = Cohttp.Code.code_of_status (Cohttp.Response.status resp);
    headers = Cohttp.Header.to_list (Cohttp.Response.headers resp);
    body }

let require_http_url uri =
  match Uri.scheme uri, Uri.host uri with
  | Some ("http" | "https"), Some host when host <> "" -> ()
  | _ -> invalid_arg "Transport: expected an HTTP(S) URL with a host"

let cohttp ?(https : https option) net : t =
  let client = Cohttp_eio.Client.make ~https:(Option.map (fun f uri flow -> (f uri flow :> connection)) https) net in
  fun ~sw req ->
    require_http_url req.uri;
    if Uri.scheme req.uri = Some "https" && Option.is_none https then no_tls "cohttp";
    let resp, body = call client ~sw req in
    response resp (body :> Eio.Flow.source_ty Eio.Resource.t)

let tcp_connection ~name ~sw ~https net uri =
  require_http_url uri;
  let scheme = Option.get (Uri.scheme uri) in
  let host = Option.get (Uri.host uri) in
  let port = Option.value (Uri.port uri) ~default:(if scheme = "https" then 443 else 80) in
  if scheme = "https" && Option.is_none https then no_tls name;
  let rec connect = function
    | [] -> failwith "failed to resolve hostname"
    | addr :: rest -> (
        match Eio.Net.connect ~sw net addr with
        | socket -> (socket :> connection)
        | exception Eio.Io _ when rest <> [] -> connect rest)
  in
  let socket = connect (Eio.Net.getaddrinfo_stream ~service:(string_of_int port) net host) in
  match scheme, https with
  | "https", Some wrap -> (
      match wrap uri socket with
      | conn -> conn
      | exception e -> (try Eio.Resource.close socket with _ -> ()); raise e)
  | _ -> socket

let direct ?https net : t =
  let client = Cohttp_eio.Client.make_generic (fun ~sw uri -> tcp_connection ~name:"direct" ~sw ~https net uri) in
  fun ~sw req ->
    let resp, body = call client ~sw req in
    response resp (body :> Eio.Flow.source_ty Eio.Resource.t)

module Tracked_body = struct
  type t = { inner : Eio.Flow.source_ty Eio.Resource.t; on_eof : unit -> unit }

  let read_methods = []

  let single_read t buf =
    match Eio.Flow.single_read t.inner buf with
    | n -> n
    | exception End_of_file ->
        t.on_eof ();
        raise End_of_file
end

let tracked_body inner ~on_eof : Eio.Flow.source_ty Eio.Resource.t =
  Eio.Resource.T ({ Tracked_body.inner; on_eof }, Eio.Flow.Pi.source (module Tracked_body))

let reusable (resp : Http.Response.t) =
  let headers = Http.Response.headers resp in
  Http.Response.is_keep_alive resp
  && (Http.Header.get headers "content-length" <> None
     || Http.Header.get_transfer_encoding headers = Http.Transfer.Chunked)

type idle = { conn : connection; since : Mtime.t }

let drain_grace = 0.1
let drain_limit = 64 * 1024

(* Small reads are fine here even with cohttp-eio 6.3.0's body reader,
   which can copy the wrong bytes (see [Conn.read_buffer_size]) but always
   consumes the right number of them: drained bytes are discarded. *)
let drain clock body =
  let cs = Cstruct.create 4096 in
  let rec loop budget =
    budget > 0
    && match Eio.Flow.single_read body cs with n -> loop (budget - n) | exception End_of_file -> true
  in
  match Eio.Time.Timeout.run (Eio.Time.Timeout.seconds clock drain_grace) (fun () -> Ok (loop drain_limit)) with
  | Ok done_ -> done_
  | Error `Timeout -> false
  | exception (Eio.Cancel.Cancelled _ as e) -> raise e
  | exception _ -> false

let pooled ?(https : https option) ?(max_idle_per_host = 8) ?(idle_timeout = 30.0)
    ?(max_idle_connections = 64) ?(max_in_flight = 64) ~sw:pool_sw ~clock net : t =
  if max_idle_per_host < 0 || max_idle_connections < 0 || max_in_flight <= 0
     || not (Float.is_finite idle_timeout) || idle_timeout < 0. then
    invalid_arg "Transport.pooled: invalid limits";
  let slots = Eio.Semaphore.make max_in_flight in
  let draining = ref 0 in
  let clock = (clock :> Eio.Time.Mono.ty Eio.Resource.t) in
  let idle : (string * string * int, idle list) Hashtbl.t = Hashtbl.create 8 in
  let lock = Mutex.create () in
  Eio.Switch.on_release pool_sw (fun () -> Mutex.protect lock (fun () -> Hashtbl.clear idle));
  let key uri =
    let scheme = Option.get (Uri.scheme uri) in
    let port = match Uri.port uri with Some p -> p | None -> if scheme = "https" then 443 else 80 in
    (scheme, Option.get (Uri.host uri), port)
  in
  let close conn = try Eio.Resource.close conn with _ -> () in
  let fresh now { since; _ } =
    Mtime.Span.to_float_ns (Mtime.span since now) /. 1e9 <= idle_timeout
  in
  let sweep now =
    let stale = ref [] in
    Hashtbl.filter_map_inplace
      (fun _ l ->
        let keep, drop = List.partition (fresh now) l in
        stale := drop @ !stale;
        if keep = [] then None else Some keep)
      idle;
    !stale
  in
  let checkout k =
    let found, stale =
      Mutex.protect lock @@ fun () ->
      let stale = sweep (Eio.Time.Mono.now clock) in
      match Hashtbl.find_opt idle k with
      | Some ({ conn; _ } :: rest) ->
          if rest = [] then Hashtbl.remove idle k else Hashtbl.replace idle k rest;
          (Some conn, stale)
      | _ -> (None, stale)
    in
    List.iter (fun { conn; _ } -> close conn) stale;
    found
  in
  let checkin k conn =
    let kept =
      Mutex.protect lock @@ fun () ->
      let l = Option.value (Hashtbl.find_opt idle k) ~default:[] in
      let total = Hashtbl.fold (fun _ conns n -> n + List.length conns) idle 0 in
      List.length l < max_idle_per_host && total < max_idle_connections
      && (Hashtbl.replace idle k ({ conn; since = Eio.Time.Mono.now clock } :: l);
          true)
    in
    if not kept then close conn
  in
  let release k conn ~body ~read_to_end =
    if Eio.Switch.get_error pool_sw <> None then close conn
    else if read_to_end then checkin k conn
    else
      let allowed = Mutex.protect lock (fun () ->
          if !draining >= max_in_flight then false
          else (incr draining; true)) in
      if not allowed then close conn
      else
        let finish () = Mutex.protect lock (fun () -> decr draining) in
        match Eio.Fiber.fork ~sw:pool_sw (fun () ->
            Fun.protect ~finally:finish (fun () ->
                match drain clock body with
                | true -> checkin k conn
                | false -> close conn
                | exception e -> close conn; raise e)) with
        | () -> ()
        | exception _ -> finish (); close conn
  in
  let connect uri = tcp_connection ~name:"pooled" ~sw:pool_sw ~https net uri in
  fun ~sw req ->
    require_http_url req.uri;
    Eio.Switch.check pool_sw;
    Eio.Semaphore.acquire slots;
    Eio.Switch.on_release sw (fun () -> Eio.Semaphore.release slots);
    Eio.Switch.check pool_sw;
    let k = key req.uri in
    let attempt conn =
      let state = ref `Busy in
      Eio.Switch.on_release sw (fun () ->
          match !state with
          | `Reusable (body, read_to_end) -> release k conn ~body ~read_to_end
          | `Busy -> close conn);
      let client = Cohttp_eio.Client.make_generic (fun ~sw:_ _ -> conn) in
      let resp, body = Eio.Switch.run @@ fun sw -> call client ~sw req in
      let body = (body :> Eio.Flow.source_ty Eio.Resource.t) in
      if reusable resp then begin
        state := `Reusable (body, false);
        response resp (tracked_body body ~on_eof:(fun () -> state := `Reusable (body, true)))
      end
      else response resp body
    in
    match checkout k with
    | None -> attempt (connect req.uri)
    | Some conn -> (
        match attempt conn with
        | r -> r
        | exception (Eio.Cancel.Cancelled _ as e) -> raise e
        | exception e ->
            close conn;
            match req.retry with
            | Never -> raise e
            | Read_only -> attempt (connect req.uri))
