open Types
include Conn

let protocol_version = Protocol_version.(to_string V1_0)

let send_message_request t ?tenant ?configuration ?metadata message =
  { Send_message_request.tenant = with_tenant t tenant; message; configuration; metadata }

let record_message_failure (message : Message.t) result =
  Result.map_error (fun e ->
      match Error.delivery_state e with
      | Not_sent -> e
      | delivery -> Error.with_delivery ?message_id:message.message_id delivery e) result

let send_message t ?tenant ?configuration ?metadata message =
  let req = send_message_request t ?tenant ?configuration ?metadata message in
  record_message_failure message (call t t.wire.send_message req)

let send_text t ?context_id ?task_id ?configuration ?metadata text =
  send_message t ?configuration ?metadata (Message.user_text ?context_id ?task_id text)

let list_tasks t ?tenant ?context_id ?status ?page_size ?page_token ?history_length
    ?status_timestamp_after ?include_artifacts () =
  let* op = optional t "ListTasks" t.wire.list_tasks in
  call t op
    (List_tasks_request.make ?tenant:(with_tenant t tenant) ?context_id ?status ?page_size
       ?page_token ?history_length ?status_timestamp_after ?include_artifacts ())

let cancel_task t ?tenant ?metadata id =
  let req = { Cancel_task_request.tenant = with_tenant t tenant; id; metadata } in
  call t t.wire.cancel_task req

let push_notifications t =
  require_capability t "push notification support" (fun c -> c.capabilities.push_notifications)

module Push_notification = struct
  let create t (config : Task_push_notification_config.t) =
    let* () = push_notifications t in
    call t t.wire.create_push_config { config with tenant = with_tenant t config.tenant }

  let get t ?tenant ~task_id id =
    let* () = push_notifications t in
    call t t.wire.get_push_config
      { Task_push_notification_config_request.tenant = with_tenant t tenant; task_id; id }

  let list t ?tenant ?page_size ?page_token task_id =
    let* () = push_notifications t in
    call t t.wire.list_push_configs
      { List_task_push_notification_configs_request.tenant = with_tenant t tenant; task_id;
        page_size; page_token }

  let delete t ?tenant ~task_id id =
    let* () = push_notifications t in
    call t t.wire.delete_push_config
      { Task_push_notification_config_request.tenant = with_tenant t tenant; task_id; id }
end

let create_task_push_notification_config = Push_notification.create
let get_task_push_notification_config = Push_notification.get
let list_task_push_notification_configs = Push_notification.list
let delete_task_push_notification_config = Push_notification.delete

let get_extended_agent_card t ?tenant () =
  let* () =
    require_capability t "an extended Agent Card" (fun c -> c.capabilities.extended_agent_card)
  in
  call t t.wire.get_extended_agent_card { Get_extended_agent_card_request.tenant = with_tenant t tenant }

module Event_stream = Streaming.Event_stream

let send_streaming_message t ?tenant ?configuration ?metadata ?(accumulate = true)
    ?(on_event = ignore) message =
  let req = send_message_request t ?tenant ?configuration ?metadata message in
  record_message_failure message
    (Streaming.run t ?tenant ~accumulate t.wire.send_streaming_message req ~on_event)

let subscribe_to_task t ?tenant ?(accumulate = true) ?(on_event = ignore) id =
  let req = { Subscribe_to_task_request.tenant = with_tenant t tenant; id } in
  Streaming.run t ?tenant ~expected_task_id:id ~accumulate t.wire.subscribe_to_task req ~on_event

let open_streaming_message t ~sw ?tenant ?configuration ?metadata ?(accumulate = true) message =
  let* () = ensure_open t in
  let req = send_message_request t ?tenant ?configuration ?metadata message in
  Event_stream.open_ ~sw (fun ~on_event ->
      record_message_failure message
        (Streaming.run t ?tenant ~accumulate t.wire.send_streaming_message req ~on_event))

let open_task_subscription t ~sw ?tenant ?(accumulate = true) id =
  let* () = ensure_open t in
  let req = { Subscribe_to_task_request.tenant = with_tenant t tenant; id } in
  Event_stream.open_ ~sw (Streaming.run t ?tenant ~expected_task_id:id ~accumulate t.wire.subscribe_to_task req)

(* Fetch until the task settles. *)
let poll_task ~clock (policy : Poll.t) ~last fetch =
  let rec loop delay =
    let* task =
      match fetch () with
      | Ok task -> Ok task
      | Error e ->
          Error (match !last with
            | Some task -> Error.with_delivery (Accepted task) e
            | None -> e)
    in
    let* task =
      match !last with
      | Some previous -> (
          match previous.context_id, task.Task.context_id with
          | Some expected, Some actual when not (Context_id.equal expected actual) ->
              Error (Error.with_delivery (Accepted previous)
                       (Error.Invalid_response "poll changed context id"))
          | Some context, None -> Ok { task with context_id = Some context }
          | _ -> Ok task)
      | None -> Ok task
    in
    last := Some task;
    match Lifecycle.Outcome.of_task task with
    | Some outcome -> Ok (task, outcome)
    | None ->
        Eio.Time.Mono.sleep clock delay;
        loop (Float.min policy.max_interval (delay *. policy.backoff))
  in
  loop policy.interval

(* Run [f] for at most [timeout] seconds; on expiry, report the last task
   [f] saw. *)
let with_poll_timeout t ~timeout f =
  let* () = ensure_open t in
  let last = ref None in
  if Float.is_nan timeout || timeout <= 0. then invalid_arg "timeout must be positive";
  if timeout = Float.infinity then f ~last
  else match Eio.Time.Timeout.run (Eio.Time.Timeout.seconds t.clock timeout) (fun () -> Ok (f ~last)) with
    | Ok r -> r
    | Error `Timeout -> Error (Error.Poll_timeout { last_task = !last })

let wait_for_task t ?tenant ?history_length ?(poll = Poll.default) ~timeout id =
  with_poll_timeout t ~timeout @@ fun ~last ->
  Result.map fst (poll_task ~clock:t.clock poll ~last (fun () -> get_task t ?tenant ?history_length id))

let send_message_and_wait t ?tenant ?configuration ?metadata ?history_length
    ?(poll = Poll.default) ~timeout message =
  let result =
    with_poll_timeout t ~timeout @@ fun ~last ->
    let* resp = send_message t ?tenant ?configuration ?metadata message in
    match resp with
    | Send_message_response.Message m -> Ok (Lifecycle.Outcome.of_message m)
    | Task task -> (
        match Lifecycle.Outcome.of_task task with
        | Some outcome -> Ok outcome
        | None ->
            last := Some task;
            Result.map snd (poll_task ~clock:t.clock poll ~last (fun () -> get_task t ?tenant ?history_length task.id)))
  in
  record_message_failure message result

let send_text_and_wait t ?tenant ?context_id ?task_id ?configuration ?metadata ?history_length
    ?poll ~timeout text =
  send_message_and_wait t ?tenant ?configuration ?metadata ?history_length ?poll ~timeout
    (Message.user_text ?context_id ?task_id text)

let well_known_path = "/.well-known/agent-card.json"

let agent_card_uri base =
  let path = Uri.path base in
  if Filename.check_suffix path ".json" then base
  else
    Uri.with_path base (strip_trailing_slash path ^ well_known_path)

let fetch_agent_card ?(auth = Auth.none) ?(headers = []) ?(timeout = default_timeout)
    ?(max_response_size = default_max_response_size) ~clock ~transport base =
  let* () = validate_url base in
  let clock = (clock :> Eio.Time.Mono.ty Eio.Resource.t) in
  let uri = agent_card_uri base in
  Log.debug (fun m -> m "GET %s" (redact_uri uri));
  with_timeout clock (Some timeout) "fetching Agent Card" @@ fun () ->
  Eio.Switch.run @@ fun sw ->
  let* auth = auth_headers auth in
  let req =
    { Transport.meth = `GET; retry = Read_only; uri;
      headers = [ ("Accept", "application/json"); ("A2A-Version", protocol_version) ]
        @ headers @ auth;
      body = None }
  in
  let* resp = send transport ~sw "fetching Agent Card" req in
  let* body = read_all ~limit:max_response_size resp.body in
  Codec.decode_string Codec.agent_card body
  |> Result.map_error (fun msg -> Error.Invalid_response ("Agent Card " ^ msg))

let default_bindings = Protocol_binding.[ Jsonrpc; Http_json ]

let select ?protocol_version ?(bindings = default_bindings) (card : Agent_card.t) =
  let wanted = match protocol_version with Some v -> [ v ] | None -> Protocol_version.supported in
  let usable v (i : Agent_interface.t) =
    match (i.protocol_version, i.protocol_binding) with
    | Known iv, Known b when iv = v && List.mem b bindings ->
        Option.map (fun p -> (i, p)) (Protocol.make v b)
    | _ -> None
  in
  match List.find_map (fun v -> List.find_map (usable v) card.supported_interfaces) wanted with
  | Some found -> Ok found
  | None ->
      let show to_string = function Known x -> to_string x | Unknown s -> s in
      let offered =
        card.supported_interfaces
        |> List.map (fun (i : Agent_interface.t) ->
               Printf.sprintf "%s %s"
                 (show Protocol_binding.to_string i.protocol_binding)
                 (show Protocol_version.to_string i.protocol_version))
        |> String.concat ", "
      in
      let needed v =
        let bs = List.filter (fun b -> Protocol.make v b <> None) bindings in
        Printf.sprintf "%s with protocol %s.x"
          (String.concat " or " (List.map Protocol_binding.to_string bs))
          (Protocol_version.to_string v)
      in
      Error
        (Error.No_compatible_interface
           (Printf.sprintf "need %s; agent offers [%s]"
              (String.concat ", or " (List.map needed wanted))
              offered))

let select_interface ?protocol_version ?bindings card =
  Result.map fst (select ?protocol_version ?bindings card)

let rebase_endpoint ~onto url =
  let url = Uri.with_scheme url (Uri.scheme onto) in
  let url = Uri.with_host url (Uri.host onto) in
  Uri.with_port url (Uri.port onto)

let of_agent_card ?scope ?config ?auth ?headers ?extensions ?timeout ?stream_idle_timeout
    ?max_response_size ?reconnect ?protocol_version ?bindings ?(rewrite_endpoint = Fun.id)
    ~clock ~transport (card : Agent_card.t) =
  let* () = ensure_scope scope in
  let* iface, protocol = select ?protocol_version ?bindings card in
  let endpoint = rewrite_endpoint iface.url in
  let* () = validate_url endpoint in
  Log.debug (fun m -> m "using %a at %s" Protocol.pp protocol (redact_uri endpoint));
  Ok
    (create ?scope ?config ?auth ?headers ?tenant:iface.tenant ?extensions ?timeout ?stream_idle_timeout
       ?max_response_size ?reconnect ~card ~protocol ~clock ~transport endpoint)

let default_port u =
  match (Uri.port u, Uri.scheme u) with
  | (Some _ as p), _ -> p
  | None, Some "https" -> Some 443
  | None, Some "http" -> Some 80
  | None, _ -> None

let same_origin a b =
  let origin u =
    let lower = Option.map String.lowercase_ascii in
    let u = Uri.with_scheme u (lower (Uri.scheme u)) in
    (Uri.scheme u, lower (Uri.host u), default_port u)
  in
  origin a = origin b

let connect ?scope ?config ?(auth = Auth.none) ?(card_auth = auth) ?card_headers ?(headers = []) ?extensions ?timeout
    ?stream_idle_timeout ?max_response_size ?reconnect ?protocol_version ?bindings
    ?rewrite_endpoint ?(trust_endpoint = fun _ -> false) ~clock ~transport base =
  let* () = ensure_scope scope in
  let config = Config.resolve ?config ?timeout ?stream_idle_timeout ?max_response_size ?reconnect () in
  let* card =
    fetch_agent_card ~auth:card_auth ~headers:(Option.value card_headers ~default:headers) ~timeout:config.timeout
      ~max_response_size:config.max_response_size ~clock ~transport base
  in
  let* t =
    of_agent_card ?scope ~config ~auth ~headers ?extensions ?protocol_version ?bindings ?rewrite_endpoint ~clock ~transport card
  in
  if same_origin base t.endpoint || trust_endpoint t.endpoint
  then Ok t
  else Error (Error.Untrusted_endpoint { card = base; endpoint = t.endpoint })
