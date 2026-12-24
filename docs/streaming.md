# Streaming

The snippets assume `open A2a_client` and a `client`.

```ocaml
let report () =
  send_streaming_message client (Message.user_text "Write a report")
    ~on_event:(function
      | Stream_response.Task t -> Printf.printf "task %s\n%!" (Task_id.to_string t.id)
      | Message m -> print_endline (Message.text m)
      | Status_update e -> Printf.printf "[%s]\n%!" (Task_state.to_string e.status.state)
      | Artifact_update e -> print_string (Artifact.text e.artifact))
(* : (Outcome.t, Error.t) result, with all updates folded into the final task *)
```

- **Delivery:** events are parsed from the socket as bytes arrive and passed to `on_event` one at a time. The response is never buffered as a whole.
- **Normal end:** the stream finishes after a `Message`, or when the task reaches a terminal state. In input-required or auth-required, the client keeps reading, as the spec asks (§7.6.1). If the server closes the stream in one of those states, that counts as a normal end.
- **Early close:** if the stream closes at any other point, the underlying error is `Stream_ended` and `Error.delivery_state` carries the last known task when available. You can resume with `subscribe_to_task` or `wait_for_task`, or let the client do it (below).
- **Stopping and cleanup:** to stop early, cancel the calling fiber, for example with `Eio.Fiber.first` or `Eio.Time.with_timeout`. If `on_event` raises, the exception propagates to the caller. In every case the connection is closed.
- **Capability check:** when the client was built from an Agent Card that does not declare `capabilities.streaming`, the call fails locally with `Unsupported_capability`.
- **Final state:** the result folds every update into the task. If you only consume the events (for example A2UI agents that send many status messages), pass `~accumulate:false`: the outcome's task then carries its id, context, status and metadata but no history or artifacts, and history and artifacts do not accumulate. All streams have a configurable total byte budget (64 MiB by default), including resumed exchanges.

## Reading events one at a time

`open_streaming_message` (and `open_task_subscription`) return an `Event_stream.t` that you read with `Event_stream.next`. It returns once the agent has accepted the request and sent its first event, so a relay can decide its own status code before writing anything:

```ocaml
let relay ~respond_502 ~write_sse ~log_error =
  Eio.Switch.run @@ fun sw ->
  match open_streaming_message client ~sw ~accumulate:false (Message.user_text "Build the UI") with
  | Error _ -> respond_502 ()                    (* refused, HTTP error, or agent error *)
  | Ok stream ->
      let rec loop () =
        match Event_stream.next stream with
        | Ok (Some ev) -> write_sse (Codec.stream_response_to_json ev); loop ()
        | Ok None -> ()                          (* ended normally *)
        | Error e -> log_error (Format.asprintf "%a" Error.pp_safe e)  (* e.g. Stream_ended *)
      in
      loop ()
```

- `next` returns `Ok None` after the last event, and the same error as `send_streaming_message` if the stream ends otherwise; `Event_stream.outcome` then gives the final state. Reconnection works as for the push form.
- An event is read from the socket only after the previous one was taken with `next`.
- `Event_stream.close` stops reading and releases the connection; leaving `sw` does the same.

## Resuming broken streams

With a `Reconnect` policy, a stream that breaks before the task settles is re-attached with `SubscribeToTask`:

```ocaml
let watch url f =
  with_client url f ~stream_idle_timeout:60.
    ~reconnect:(Reconnect.make ~max_attempts:5 ~max_total_attempts:50 ~max_elapsed:3600. ())
```

- **Triggers:** the server closing the stream early, a transport error, or `stream_idle_timeout`. Agent errors, HTTP errors and malformed events are returned as they are.
- **State:** `SubscribeToTask` starts with a snapshot of the task, delivered to `on_event` as a `Task` event. Events missed while disconnected are not replayed, but their effect is in the snapshot. `Last-Event-ID` is sent when the server gave event ids.
- **Task already over:** if the agent refuses to subscribe (`Unsupported_operation`, for example because the task ended meanwhile), the client fetches the task with `GetTask` and returns its final state; if it is still running, later attempts poll with `GetTask` instead of subscribing.
- **Backoff:** the delay starts at `delay`, is multiplied by `backoff` (default 2) after each failed attempt up to `max_delay`, and is at least the server's SSE `retry` hint. An attempt that receives events resets the count. After `max_attempts` failures in a row, the last error is returned.
- **Limits on the whole call:** because progress resets the count, an agent that sends a snapshot and hangs up every time would be retried forever. `max_total_attempts` bounds all attempts of a call, and `max_elapsed` the seconds after the first interruption in which an attempt may start. The defaults are 50 total attempts and 3600 seconds. Neither limit cuts a stream that is delivering events.
- **Not resumable:** a stream that closes before naming a task. The default policy, `Reconnect.none`, never reconnects.
