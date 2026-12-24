# Error handling

Operations return `(_, A2a_client.Error.t) result`. Eio cancellation, invalid caller configuration and exceptions from user callbacks such as `on_event` propagate. Authentication callback failures are returned as errors.

| Constructor | Meaning |
| --- | --- |
| `Rpc_error { code; message; details }` | The agent returned an A2A error: a JSON-RPC error, or with REST a `google.rpc.Status`. `code` is a variant such as `Task_not_found`, `Task_not_cancelable` or `Version_not_supported`, or one of the standard JSON-RPC codes; a REST error with an unknown `reason` is `Other status`. `Error.error_info` extracts a `google.rpc.ErrorInfo` detail |
| `Http_error { status; body }` | Non-2xx HTTP status that is not an A2A error. `body` is an excerpt of up to 1 KiB |
| `Transport_error { failure; message; exn }` | A network failure. `failure` tells which: `Connect_failed` (refused or connect timeout; the request was not sent), `Name_resolution_failed`, `Connection_lost` (reset or closed during the exchange; the agent may have processed the request) or `Other` (e.g. TLS). `exn` is the exception the transport raised, e.g. to match your TLS library's |
| `Invalid_url reason` | The URL given to `with_client`, `Runtime.connect` or `connect_env` is not `http(s)://host…`. Nothing was sent |
| `Untrusted_endpoint { card; endpoint }` | The Agent Card names an endpoint on another origin without explicit approval. See [credentials](production.md#credentials) |
| `Authentication_failed exn` | The credential provider raised before sending the request |
| `Client_closed` | The owning client/runtime scope has ended |
| `Interaction_failed { delivery; message_id; cause }` | A failed interaction with its delivery state, original message id and underlying error |
| `Timeout what` | `timeout` or `stream_idle_timeout` elapsed |
| `Invalid_response msg` | Bad JSON, a JSON-RPC envelope violation, a schema violation (for example `at $.result.task.status.state: unknown TaskState "done"`) or an oversized body |
| `Stream_ended { last_task }` | The stream closed before the task settled |
| `Poll_timeout { last_task }` | Polling gave up |
| `No_compatible_interface`, `Unsupported_capability` | Checked locally. `No_compatible_interface`: the Agent Card has no usable interface. `Unsupported_capability`: the card does not declare a capability the call needs, or the protocol version lacks the operation |

An `Error` means that the exchange failed. A task that ended badly is a result: `Ok (Outcome.Failed task)`.

## Is it safe to send again?

Inspect a failed sending operation with `Error.delivery_state`:

- `Not_sent`: the agent did not receive the message. Retrying is safe.
- `Possibly_sent`: the SDK cannot determine if the agent processed the message. The original id is available through `Error.message_id` when known.
- `Accepted task`: the agent returned a task. Poll or subscribe to that task to recover the result. This state is preserved even if a subsequent poll fails to connect.

```ocaml
let recover client error =
  match Error.delivery_state error with
  | Error.Accepted task -> wait_for_task client ~timeout:300. task.id
  | Not_sent | Possibly_sent -> Error error
```

For conversations, `Conversation.resume chat error` recovers an accepted task and updates the conversation. For ambiguous failures, keep the original message id for reconciliation with your agent.

`Error.cause error` gives the underlying RPC, HTTP, transport, timeout or validation error, including when recovery metadata was added. Connection failures on later polling attempts do not erase the accepted task.

## Showing and logging errors

- `Error.to_string` and `Error.pp` are for people. They include what the agent said, such as an excerpt of an HTTP error body.
- `Error.pp_safe` is for logs: the kind of error and numeric codes, and no free-form text that came from the agent or the transport, as such text may repeat message contents or credentials. The library's own logs use it.
