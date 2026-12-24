open Types

type t = {
  protocol : Protocol.t;
  extension_headers : string list;
  send_message : (Send_message_request.t, Send_message_response.t) Op.t;
  send_streaming_message : (Send_message_request.t, Stream_response.t) Op.t;
  get_task : (Get_task_request.t, Task.t) Op.t;
  list_tasks : (List_tasks_request.t, List_tasks_response.t) Op.t option;
  cancel_task : (Cancel_task_request.t, Task.t) Op.t;
  subscribe_to_task : (Subscribe_to_task_request.t, Stream_response.t) Op.t;
  create_push_config : (Task_push_notification_config.t, Task_push_notification_config.t) Op.t;
  get_push_config : (Task_push_notification_config_request.t, Task_push_notification_config.t) Op.t;
  list_push_configs :
    ( List_task_push_notification_configs_request.t,
      List_task_push_notification_configs_response.t )
    Op.t;
  delete_push_config : (Task_push_notification_config_request.t, unit) Op.t;
  get_extended_agent_card : (Get_extended_agent_card_request.t, Agent_card.t) Op.t;
}

let v1_0 binding =
  let op retry name (meth, path) encode decode =
    match binding with
    | Protocol_binding.Jsonrpc -> Jsonrpc.op ~retry ~meth:name encode decode
    | Http_json -> Rest.op ~retry ~meth ~path encode decode
  in
  { protocol = V1_0 binding; extension_headers = [ "A2A-Extensions" ];
    send_message =
      op Never "SendMessage" (`POST, "/message:send") Codec.send_message_request_to_json
        Codec.send_message_response;
    send_streaming_message =
      op Never "SendStreamingMessage" (`POST, "/message:stream") Codec.send_message_request_to_json
        Codec.stream_response;
    get_task = op Read_only "GetTask" (`GET, "/tasks/{id}") Codec.get_task_request_to_json Codec.task;
    list_tasks =
      Some (op Read_only "ListTasks" (`GET, "/tasks") Codec.list_tasks_request_to_json Codec.list_tasks_response);
    cancel_task =
      op Never "CancelTask" (`POST, "/tasks/{id}:cancel") Codec.cancel_task_request_to_json Codec.task;
    subscribe_to_task =
      op Read_only "SubscribeToTask" (`POST, "/tasks/{id}:subscribe")
        Codec.subscribe_to_task_request_to_json Codec.stream_response;
    create_push_config =
      op Never "CreateTaskPushNotificationConfig" (`POST, "/tasks/{taskId}/pushNotificationConfigs")
        Codec.task_push_notification_config_to_json Codec.task_push_notification_config;
    get_push_config =
      op Read_only "GetTaskPushNotificationConfig" (`GET, "/tasks/{taskId}/pushNotificationConfigs/{id}")
        Codec.task_push_notification_config_request_to_json Codec.task_push_notification_config;
    list_push_configs =
      op Read_only "ListTaskPushNotificationConfigs" (`GET, "/tasks/{taskId}/pushNotificationConfigs")
        Codec.list_task_push_notification_configs_request_to_json
        Codec.list_task_push_notification_configs_response;
    delete_push_config =
      op Never "DeleteTaskPushNotificationConfig"
        (`DELETE, "/tasks/{taskId}/pushNotificationConfigs/{id}")
        Codec.task_push_notification_config_request_to_json Codec_base.empty;
    get_extended_agent_card =
      op Read_only "GetExtendedAgentCard" (`GET, "/extendedAgentCard")
        Codec.get_extended_agent_card_request_to_json Codec.agent_card }

let v0_3 =
  let op retry meth encode decode = Jsonrpc.op ~retry ~meth encode decode in
  { protocol = V0_3; extension_headers = [ "A2A-Extensions"; "X-A2A-Extensions" ];
    send_message =
      op Never "message/send" Codec_v0_3.send_message_request_to_json Codec_v0_3.send_message_response;
    send_streaming_message =
      op Never "message/stream" Codec_v0_3.send_message_request_to_json Codec_v0_3.stream_response;
    get_task = op Read_only "tasks/get" Codec_v0_3.get_task_request_to_json Codec_v0_3.task;
    list_tasks = None;
    cancel_task = op Never "tasks/cancel" Codec_v0_3.cancel_task_request_to_json Codec_v0_3.task;
    subscribe_to_task =
      op Read_only "tasks/resubscribe" Codec_v0_3.subscribe_to_task_request_to_json Codec_v0_3.stream_response;
    create_push_config =
      op Never "tasks/pushNotificationConfig/set" Codec_v0_3.task_push_notification_config_to_json
        Codec_v0_3.task_push_notification_config;
    get_push_config =
      op Read_only "tasks/pushNotificationConfig/get"
        Codec_v0_3.task_push_notification_config_request_to_json
        Codec_v0_3.task_push_notification_config;
    list_push_configs =
      op Read_only "tasks/pushNotificationConfig/list"
        Codec_v0_3.list_task_push_notification_configs_request_to_json
        Codec_v0_3.list_task_push_notification_configs_response;
    delete_push_config =
      op Never "tasks/pushNotificationConfig/delete"
        Codec_v0_3.task_push_notification_config_request_to_json Codec_base.empty;
    get_extended_agent_card =
      op Read_only "agent/getAuthenticatedExtendedCard" (fun _ -> `Null) Codec.agent_card }

let v1_0_jsonrpc = v1_0 Jsonrpc
let v1_0_rest = v1_0 Http_json

let make : Protocol.t -> t = function
  | V1_0 Jsonrpc -> v1_0_jsonrpc
  | V1_0 Http_json -> v1_0_rest
  | V0_3 -> v0_3
