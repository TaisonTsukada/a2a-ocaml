module Code = struct
  type t =
    | Parse_error
    | Invalid_request
    | Method_not_found
    | Invalid_params
    | Internal_error
    | Task_not_found
    | Task_not_cancelable
    | Push_notification_not_supported
    | Unsupported_operation
    | Content_type_not_supported
    | Invalid_agent_response
    | Extended_agent_card_not_configured
    | Extension_support_required
    | Version_not_supported
    | Other of int

  let of_int = function
    | -32700 -> Parse_error
    | -32600 -> Invalid_request
    | -32601 -> Method_not_found
    | -32602 -> Invalid_params
    | -32603 -> Internal_error
    | -32001 -> Task_not_found
    | -32002 -> Task_not_cancelable
    | -32003 -> Push_notification_not_supported
    | -32004 -> Unsupported_operation
    | -32005 -> Content_type_not_supported
    | -32006 -> Invalid_agent_response
    | -32007 -> Extended_agent_card_not_configured
    | -32008 -> Extension_support_required
    | -32009 -> Version_not_supported
    | n -> Other n

  let to_int = function
    | Parse_error -> -32700
    | Invalid_request -> -32600
    | Method_not_found -> -32601
    | Invalid_params -> -32602
    | Internal_error -> -32603
    | Task_not_found -> -32001
    | Task_not_cancelable -> -32002
    | Push_notification_not_supported -> -32003
    | Unsupported_operation -> -32004
    | Content_type_not_supported -> -32005
    | Invalid_agent_response -> -32006
    | Extended_agent_card_not_configured -> -32007
    | Extension_support_required -> -32008
    | Version_not_supported -> -32009
    | Other n -> n

  let to_string = function
    | Parse_error -> "JSONParseError"
    | Invalid_request -> "InvalidRequestError"
    | Method_not_found -> "MethodNotFoundError"
    | Invalid_params -> "InvalidParamsError"
    | Internal_error -> "InternalError"
    | Task_not_found -> "TaskNotFoundError"
    | Task_not_cancelable -> "TaskNotCancelableError"
    | Push_notification_not_supported -> "PushNotificationNotSupportedError"
    | Unsupported_operation -> "UnsupportedOperationError"
    | Content_type_not_supported -> "ContentTypeNotSupportedError"
    | Invalid_agent_response -> "InvalidAgentResponseError"
    | Extended_agent_card_not_configured -> "ExtendedAgentCardNotConfiguredError"
    | Extension_support_required -> "ExtensionSupportRequiredError"
    | Version_not_supported -> "VersionNotSupportedError"
    | Other n -> Printf.sprintf "error %d" n

  let reasons =
    [ (Parse_error, "PARSE_ERROR"); (Invalid_request, "INVALID_REQUEST");
      (Method_not_found, "METHOD_NOT_FOUND"); (Invalid_params, "INVALID_PARAMS");
      (Internal_error, "INTERNAL_ERROR"); (Task_not_found, "TASK_NOT_FOUND");
      (Task_not_cancelable, "TASK_NOT_CANCELABLE");
      (Push_notification_not_supported, "PUSH_NOTIFICATION_NOT_SUPPORTED");
      (Unsupported_operation, "UNSUPPORTED_OPERATION");
      (Content_type_not_supported, "CONTENT_TYPE_NOT_SUPPORTED");
      (Invalid_agent_response, "INVALID_AGENT_RESPONSE");
      (Extended_agent_card_not_configured, "EXTENDED_AGENT_CARD_NOT_CONFIGURED");
      (Extension_support_required, "EXTENSION_SUPPORT_REQUIRED");
      (Version_not_supported, "VERSION_NOT_SUPPORTED") ]

  let of_reason r = List.find_map (fun (c, s) -> if s = r then Some c else None) reasons
  let to_reason c = List.assoc_opt c reasons
end

(** What kind of network failure a [Transport_error] is. *)
module Transport_failure = struct
  type t =
    | Connect_failed
        (** No connection could be made (refused, or connecting timed out):
            the request was not sent. *)
    | Name_resolution_failed  (** The host name did not resolve. *)
    | Connection_lost
        (** The connection was reset or closed during the exchange: the
            agent may have received and processed the request. *)
    | Other
        (** Anything else, e.g. a TLS failure raised by the [~https]
            wrapper: see the [exn]. *)

  let to_string = function
    | Connect_failed -> "connect failed"
    | Name_resolution_failed -> "name resolution failed"
    | Connection_lost -> "connection lost"
    | Other -> "other"
end

type error_info = {
  reason : string;
  domain : string;
  info_metadata : (string * string) list;
}

type rpc_error = {
  code : Code.t;
  message : string;
  details : Yojson.Safe.t list;
}

type t =
  | Rpc_error of rpc_error
  | Http_error of { status : int; body : string }
  | Transport_error of { failure : Transport_failure.t; message : string; exn : exn }
      (** [message] says what failed; [exn] is the exception the transport
          raised. *)
  | Timeout of string
  | Invalid_response of string
  | Stream_ended of { last_task : Types.Task.t option }
  | Poll_timeout of { last_task : Types.Task.t option }
  | No_compatible_interface of string
  | Unsupported_capability of string
  | Invalid_url of string  (** The URL given to connect to; nothing was sent. *)
  | Untrusted_endpoint of { card : Uri.t; endpoint : Uri.t }
      (** The Agent Card fetched from [card] points to an [endpoint] on
          another origin, and credentials would have been sent there. *)

let error_info e =
  List.find_map
    (function
      | `Assoc kvs when List.assoc_opt "@type" kvs
                        = Some (`String "type.googleapis.com/google.rpc.ErrorInfo") ->
          let str k = match List.assoc_opt k kvs with Some (`String s) -> s | _ -> "" in
          let info_metadata =
            match List.assoc_opt "metadata" kvs with
            | Some (`Assoc m) ->
                List.filter_map (function k, `String v -> Some (k, v) | _ -> None) m
            | _ -> []
          in
          Some { reason = str "reason"; domain = str "domain"; info_metadata }
      | _ -> None)
    e.details

let origin u =
  Printf.sprintf "%s://%s%s"
    (Option.value (Uri.scheme u) ~default:"")
    (Option.value (Uri.host u) ~default:"")
    (Option.fold ~none:"" ~some:(Printf.sprintf ":%d") (Uri.port u))

let task_state (t : Types.Task.t) =
  (Types.Task_id.to_string t.id, Types.Task_state.to_string t.status.state)

(** For people: includes what the agent said, e.g. the excerpt of an HTTP
    error body. See {!pp_safe} for logs. *)
let pp ppf = function
  | Rpc_error { code; message; _ } ->
      Format.fprintf ppf "%s (%d): %s" (Code.to_string code) (Code.to_int code) message
  | Http_error { status; body } ->
      Format.fprintf ppf "HTTP %d%s" status (if body = "" then "" else ": " ^ body)
  | Transport_error { message; _ } -> Format.fprintf ppf "transport error: %s" message
  | Timeout what -> Format.fprintf ppf "timeout: %s" what
  | Invalid_response msg -> Format.fprintf ppf "invalid response: %s" msg
  | Stream_ended { last_task } ->
      Format.fprintf ppf "stream ended before the task settled%s"
        (match last_task with
         | Some t ->
             let id, state = task_state t in
             Printf.sprintf " (task %s, %s)" id state
         | None -> "")
  | Poll_timeout { last_task } ->
      Format.fprintf ppf "gave up waiting for task%s"
        (match last_task with
         | Some t ->
             let id, state = task_state t in
             Printf.sprintf " %s (last state %s)" id state
         | None -> "")
  | No_compatible_interface msg -> Format.fprintf ppf "no compatible interface: %s" msg
  | Unsupported_capability msg -> Format.fprintf ppf "unsupported capability: %s" msg
  | Invalid_url msg -> Format.fprintf ppf "invalid URL: %s" msg
  | Untrusted_endpoint { card; endpoint } ->
      Format.fprintf ppf
        "not sending credentials to %s: the Agent Card came from %s (see ~trust_endpoint)"
        (origin endpoint) (origin card)

(** For logs: the kind of error, codes, and task ids and states. Leaves
    out every text that came from the agent or the transport, which may
    repeat message contents or credentials. *)
let pp_safe ppf = function
  | Rpc_error { code; _ } ->
      Format.fprintf ppf "%s (%d)" (Code.to_string code) (Code.to_int code)
  | Http_error { status; _ } -> Format.fprintf ppf "HTTP %d" status
  | Transport_error { failure; _ } ->
      Format.fprintf ppf "transport error: %s" (Transport_failure.to_string failure)
  | Invalid_response _ -> Format.fprintf ppf "invalid response"
  | No_compatible_interface _ -> Format.fprintf ppf "no compatible interface"
  | (Timeout _ | Stream_ended _ | Poll_timeout _ | Unsupported_capability _ | Invalid_url _
    | Untrusted_endpoint _) as e ->
      pp ppf e

let to_string e = Format.asprintf "%a" pp e
