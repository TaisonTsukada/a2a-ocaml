# Sending messages

The snippets assume `open A2a_client` and a `client`.

| | Text | Any message |
| --- | --- | --- |
| Return the first answer | `send_text` | `send_message` |
| Wait for the outcome | `send_text_and_wait` | `send_message_and_wait` |
| Follow the progress | | `send_streaming_message` ([streaming](streaming.md)) |

The agent replies with either a `Message` or a `Task`, and the task may still be running. The functions that wait then poll `GetTask` until it is over or needs you.

## Wait for the outcome

```ocaml
let research company =
  match send_text_and_wait client ~timeout:300. ("Research " ^ company) with
  | Ok (Outcome.Message m) -> Ok (Message.text m)  (* a direct answer, no task *)
  | Ok (Completed task) -> Ok (String.concat "\n" (List.map Artifact.text task.artifacts))
  | Ok (Input_required _ | Auth_required _) -> Error "the agent needs something"
  | Ok (Failed _ | Rejected _ | Canceled _) -> Error "no result"
  | Error e -> (
      match Error.delivery_state e with
      | Error.Accepted task -> Error ("known task: " ^ Task_id.to_string task.id)
      | Not_sent | Possibly_sent -> Error (Error.to_string e))
```

- `~timeout` is mandatory. A finite value bounds the entire interaction.
- `~poll:(Poll.make ~interval ~backoff ~max_interval ())` sets the pace: the delay starts at `interval` (default 1 s), grows by `backoff` (default 1.5×) and is capped at `max_interval` (default 10 s).
- `wait_for_task client ~timeout task_id` polls a task that already exists.

To answer an agent that asks for input, see [conversations](conversations.md).

## Other content than text

```ocaml
let message =
  Message.user
    [ Part.text "Describe this image";
      Part.url ~media_type:"image/png" (Uri.of_string "https://example.com/chart.png");
      Part.data (`Assoc [ ("locale", `String "en-US") ]) ]

let response =
  send_message client message
    ~configuration:(Send_message_configuration.make ~accepted_output_modes:[ "text/plain" ] ())
```

## Ids

Task, context and message ids have their own types, so that one cannot be passed for another. Convert at the edges of your program:

```ocaml
let status id = get_task client (Task_id.of_string id)
let show (task : Task.t) = Task_id.to_string task.id
```

## Existing tasks

`get_task` and `cancel_task` take a task id. `list_tasks` returns one page of the tasks visible to the client, most recently updated first, with optional filters:

```ocaml
let rec all_working ?page_token acc =
  match list_tasks client ~status:Working ~page_size:50 ?page_token () with
  | Error e -> Error e
  | Ok { tasks; next_page_token = None; _ } -> Ok (acc @ tasks)
  | Ok { tasks; next_page_token = Some page_token; _ } -> all_working ~page_token (acc @ tasks)
```

The other filters are `context_id`, `history_length`, `status_timestamp_after` and `include_artifacts`. Protocol 0.3 has no `ListTasks`; there the call fails locally with `Unsupported_capability`.

## Push notifications

An agent can POST task updates to a webhook while no stream is open. Register the webhook with the message:

```ocaml
let push secret =
  Push_notification_config.make ~token:"check-me"
    ~authentication:(Authentication_info.make ~credentials:secret "Bearer")
    (Uri.of_string "https://my-service.example.com/a2a/webhook")

let configuration secret =
  Send_message_configuration.make ~push_notification_config:(push secret) ~return_immediately:true ()
```

or for an existing task:

```ocaml
let register task_id push =
  Push_notification.create client (Task_push_notification_config.make ~task_id push)

let configured task_id = Push_notification.list client task_id
let read task_id config_id = Push_notification.get client ~task_id config_id
let unregister task_id config_id = Push_notification.delete client ~task_id config_id
```

The agent sends `token` back in the `X-A2A-Notification-Token` header so the webhook can check where a notification came from. When the client was built from an Agent Card that does not declare `capabilities.pushNotifications`, these calls fail locally with `Unsupported_capability`. Receiving the notifications is up to your HTTP server.
