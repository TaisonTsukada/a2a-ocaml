(* Streaming calls: one SSE session per HTTP exchange, resumption with
   [SubscribeToTask] under a [Reconnect] policy, and a pull interface
   (Event_stream) on top of the push one. *)

open Types
open Conn

type state = {
  mutable task : Task_fold.t;
  mutable message : Message.t option;
  mutable last_event_id : string option;
  mutable retry : float option;
  mutable events : int;
  mutable bytes : int;
  expected_task_id : Task_id.t option;
  mutable context_id : Context_id.t option;
}

(* A terminal task, or a direct [Message] answer. *)
let finished st =
  match Task_fold.state st.task with
  | Some state -> Task_state.is_terminal state
  | None -> st.message <> None

let ended st = Error (Error.Stream_ended { last_task = Task_fold.task st.task })

(* The end of an exchange: the outcome if the agent is done for now. *)
let conclude st =
  let outcome =
    match (Task_fold.task st.task, st.message) with
    | Some task, _ -> Lifecycle.Outcome.of_task task
    | None, Some m -> Some (Lifecycle.Outcome.of_message m)
    | None, None -> None
  in
  Option.fold outcome ~none:(ended st) ~some:Result.ok

let deliver st ~on_event ev =
  let event_id, context_id = match ev with
    | Stream_response.Task task -> Some task.id, task.context_id
    | Status_update update -> Some update.task_id, update.context_id
    | Artifact_update update -> Some update.task_id, update.context_id
    | Message message -> message.task_id, message.context_id
  in
  let expected = match Task_fold.id st.task with
    | Some id -> Some id
    | None -> st.expected_task_id
  in
  let* () =
    match expected, event_id with
    | Some expected, Some actual when not (Task_id.equal expected actual) ->
        Error (Error.Invalid_response "stream changed task id")
    | _ -> Ok ()
  in
  let* () =
    match st.context_id, context_id with
    | Some expected, Some actual when not (Context_id.equal expected actual) ->
        Error (Error.Invalid_response "stream changed context id")
    | _ -> Ok ()
  in
  if st.context_id = None then st.context_id <- context_id;
  let snapshot = match ev with
    | Task task when task.context_id = None -> Stream_response.Task { task with context_id = st.context_id }
    | _ -> ev
  in
  st.task <- Task_fold.apply st.task snapshot;
  (match ev with
   | Stream_response.Message m when st.message = None -> st.message <- Some m
   | _ -> ());
  st.events <- st.events + 1;
  on_event ev;
  Ok ()

let account_bytes t st bytes =
  if bytes > t.config.max_stream_bytes - st.bytes then
    Error (Error.Invalid_response "stream exceeds configured byte limit")
  else (st.bytes <- st.bytes + bytes; Ok ())

let attempt t (op : _ Op.t) req ~st ~on_event =
  let r = op.prepare req in
  let id = request_id r in
  Log.debug (fun m -> m "%s -> %s (id %s, streaming)" op.name (redact_uri t.endpoint) id);
  Eio.Switch.run @@ fun sw ->
  let extra_headers =
    ("Cache-Control", "no-store")
    :: (match st.last_event_id with Some i -> [ ("Last-Event-ID", i) ] | None -> [])
  in
  let* resp =
    with_timeout t.clock (Some t.config.timeout) (op.name ^ " response") @@ fun () ->
    let* req = http_request t r ~accept:"text/event-stream" ~extra_headers in
    let* resp = send ?error_of_body:r.error_of_body t.transport ~sw "sending request" req in
    match Transport.media_type resp.headers with
      | Some "text/event-stream" -> Ok (`Stream resp)
      | _ ->
          let* body = read_all ~limit:(min t.config.max_response_size (t.config.max_stream_bytes - st.bytes)) resp.body in
          let* () = account_bytes t st (String.length body) in
          Ok (`Single body)
  in
  match resp with
  | `Stream resp ->
      let parser = Sse.create ~max_event_size:t.config.max_response_size () in
      let cs = Cstruct.create read_buffer_size in
      let read_chunk () =
        with_timeout t.clock t.config.stream_idle_timeout "waiting for stream data" @@ fun () ->
        guard ~after_send:true "reading stream" @@ fun () ->
        let remaining = t.config.max_stream_bytes - st.bytes in
        let len = max 1 (min read_buffer_size remaining) in
        match Eio.Flow.single_read resp.body (Cstruct.sub cs 0 len) with
        | n -> Some (Cstruct.to_string ~len:n cs)
        | exception End_of_file -> None
      in
      let rec loop () =
        let* chunk = read_chunk () in
        match chunk with
        | None -> conclude st
        | Some chunk -> (
            let* () = account_bytes t st (String.length chunk) in
            match Sse.feed parser chunk with
            | Error (`Event_too_large n) ->
                Error (Error.Invalid_response (Printf.sprintf "SSE event exceeds %d bytes" n))
            | Ok events -> handle_events events)
      and handle_events = function
        | [] -> loop ()
        | ({ event_type = Some typ; _ } : Sse.event) :: rest when typ <> "message" && typ <> "error" ->
            Log.debug (fun m -> m "%s: ignoring an SSE event of another type" op.name);
            handle_events rest
        | (ev : Sse.event) :: rest ->
            if ev.id <> None then st.last_event_id <- ev.id;
            Option.iter (fun ms -> st.retry <- Some (float_of_int ms /. 1000.)) ev.retry;
            let* sr = r.decode ev.data in
            let* () = deliver st ~on_event sr in
            if finished st then conclude st else handle_events rest
      in
      let r = loop () in
      Log.debug (fun m -> m "%s stream closed (id %s)" op.name id);
      r
  | `Single body ->
      let* sr = r.decode body in
      let* () = deliver st ~on_event sr in
      conclude st

let resumable = function
  | Error.Stream_ended _ | Transport_error _ | Timeout _ -> true
  | _ -> false

let run t ?tenant ?expected_task_id ~accumulate (op : _ Op.t) req ~on_event :
    (Lifecycle.Outcome.t, Error.t) result =
  let* () = ensure_open t in
  let* () = require_capability t "streaming support" (fun c -> c.capabilities.streaming) in
  let st =
    { task = Task_fold.empty ~accumulate; message = None; last_event_id = None; retry = None;
      events = 0; bytes = 0; expected_task_id; context_id = None }
  in
  let policy = t.config.reconnect in
  let resync task_id =
    let* task = get_task t ?tenant task_id in
    let* () = deliver st ~on_event (Stream_response.Task task) in
    conclude st
  in
  let subscribable = ref true in
  let resume task_id =
    if not !subscribable then (resync task_id, false)
    else
      let before = st.events in
      match
        attempt t t.wire.subscribe_to_task
          { Subscribe_to_task_request.tenant = with_tenant t tenant; id = task_id } ~st ~on_event
      with
      | Error (Error.Rpc_error { code = Unsupported_operation; _ }) ->
          subscribable := false;
          (resync task_id, false)
      | r -> (r, st.events > before)
  in
  (* Whether one more attempt, after sleeping [wait], is within the policy's
     limits. [n] counts the attempts without progress, [total] all of them;
     time counts from the first interruption. *)
  let first_interruption = ref None in
  let allowed ~n ~total ~wait =
    let now = Eio.Time.Mono.now t.clock in
    let since = match !first_interruption with Some i -> i | None -> now in
    first_interruption := Some since;
    let elapsed = Mtime.Span.to_float_ns (Mtime.span since now) /. 1e9 in
    n < policy.Reconnect.max_attempts
    && total < policy.max_total_attempts
    && elapsed +. wait <= policy.max_elapsed
  in
  let rec retry ~attempt:n ~total ~delay result =
    let wait = Float.max delay (Option.value st.retry ~default:0.) in
    match (result, Task_fold.id st.task) with
    | Error e, Some task_id when resumable e && allowed ~n ~total ~wait ->
        Log.info (fun m ->
            m "stream interrupted (%a); reconnecting in %gs (%d/%d)" Error.pp_safe e wait (n + 1) policy.max_attempts);
        Eio.Time.Mono.sleep t.clock wait;
        if allowed ~n ~total ~wait:0. then (
          let result, progressed = resume task_id in
          let n, delay =
            if progressed then (0, policy.delay)
            else (n + 1, Float.min policy.max_delay (delay *. policy.backoff))
          in
          retry ~attempt:n ~total:(total + 1) ~delay result)
        else result
    | _ -> result
  in
  let result = retry ~attempt:0 ~total:0 ~delay:policy.delay (attempt t op req ~st ~on_event) in
  Result.map_error (fun e ->
      match Task_fold.task st.task with
      | Some task -> Error.with_delivery (Accepted task) e
      | None -> e) result

module Event_stream = struct
  exception Closed

  type ending = Done of (Lifecycle.Outcome.t, Error.t) result | Closed_by_caller

  type t = {
    events : Stream_response.t Eio.Stream.t;  (* capacity 0: the producer waits for [next] *)
    ending : ending Eio.Promise.t;  (* resolved after the last event was taken *)
    set_ending : ending Eio.Promise.u;
    mutable producer : Eio.Switch.t option;  (* while the producer runs *)
  }

  let take t =
    match Eio.Promise.peek t.ending with
    | Some ending -> `End ending
    | None ->
        Eio.Fiber.first
          (fun () -> `Event (Eio.Stream.take t.events))
          (fun () -> `End (Eio.Promise.await t.ending))

  let next t =
    match take t with
    | `Event ev -> Ok (Some ev)
    | `End (Done (Ok _) | Closed_by_caller) -> Ok None
    | `End (Done (Error e)) -> Error e

  let outcome t = match Eio.Promise.peek t.ending with Some (Done r) -> Some r | _ -> None

  let close t =
    if Eio.Promise.try_resolve t.set_ending Closed_by_caller then
      Option.iter (fun sw -> Eio.Switch.fail sw Closed) t.producer

  let open_ ~sw produce =
    let ending, set_ending = Eio.Promise.create () in
    let started, set_started = Eio.Promise.create () in
    let t = { events = Eio.Stream.create 0; ending; set_ending; producer = None } in
    let on_event ev =
      ignore (Eio.Promise.try_resolve set_started ());
      Eio.Stream.add t.events ev
    in
    (* A daemon, so that [sw] does not wait for a stream nobody reads. *)
    Eio.Fiber.fork_daemon ~sw (fun () ->
        Fun.protect
          ~finally:(fun () ->
            t.producer <- None;
            ignore (Eio.Promise.try_resolve set_ending Closed_by_caller))
          (fun () ->
            (match
               Eio.Switch.run (fun psw ->
                   t.producer <- Some psw;
                   produce ~on_event)
             with
             | r -> ignore (Eio.Promise.try_resolve set_ending (Done r))
             | exception Closed -> ());
            `Stop_daemon));
    match
      Eio.Fiber.first
        (fun () -> Eio.Promise.await started; Ok t)
        (fun () ->
          match Eio.Promise.await ending with Done (Error e) -> Error e | _ -> Ok t)
    with
    | r -> r
    | exception e ->
        close t;
        raise e
end
