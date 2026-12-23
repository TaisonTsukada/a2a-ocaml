# Error handling

Every operation returns `(_, A2a_client.Error.t) result`. The only exception that can escape is Eio cancellation.

| Constructor | Meaning |
| --- | --- |
| `Rpc_error { code; message; details }` | The agent returned an A2A error: a JSON-RPC error, or with REST a `google.rpc.Status`. `code` is a variant such as `Task_not_found`, `Task_not_cancelable` or `Version_not_supported`, or one of the standard JSON-RPC codes; a REST error with an unknown `reason` is `Other status`. `Error.error_info` extracts a `google.rpc.ErrorInfo` detail |
| `Http_error { status; body }` | Non-2xx HTTP status that is not an A2A error. `body` is an excerpt of up to 1 KiB |
| `Transport_error { failure; message; exn }` | A network failure. `failure` tells which: `Connect_failed` (refused or connect timeout; the request was not sent), `Name_resolution_failed`, `Connection_lost` (reset or closed during the exchange; the agent may have processed the request) or `Other` (e.g. TLS). `exn` is the exception the transport raised, e.g. to match your TLS library's |
| `Invalid_url reason` | The URL given to `with_client`, `Runtime.connect` or `connect_env` is not `http(s)://host…`. Nothing was sent |
| `Untrusted_endpoint { card; endpoint }` | The Agent Card names an endpoint on another origin, and credentials would have been sent there. See [credentials](production.md#credentials) |
| `Timeout what` | `timeout` or `stream_idle_timeout` elapsed |
| `Invalid_response msg` | Bad JSON, a JSON-RPC envelope violation, a schema violation (for example `at $.result.task.status.state: unknown TaskState "done"`) or an oversized body |
| `Stream_ended { last_task }` | The stream closed before the task settled |
| `Poll_timeout { last_task }` | Polling gave up |
| `No_compatible_interface`, `Unsupported_capability` | Checked locally. `No_compatible_interface`: the Agent Card has no usable interface. `Unsupported_capability`: the card does not declare a capability the call needs, or the protocol version lacks the operation |

An `Error` means that the exchange failed. A task that ended badly is a result: `Ok (Outcome.Failed task)`.

## Is it safe to send again?

```ocaml
let not_sent : Error.t -> bool = function
  | Transport_error { failure = Connect_failed | Name_resolution_failed; _ }
  | Invalid_url _ | Untrusted_endpoint _ | No_compatible_interface _ | Unsupported_capability _ -> true
  | _ -> false
```

After any other error the agent may have processed the message. When the error carries `last_task`, look at that task before sending again:

```ocaml
let settle : Error.t -> (Task.t, Error.t) result = function
  | Poll_timeout { last_task = Some task } | Stream_ended { last_task = Some task } ->
      wait_for_task client ~timeout:300. task.id
  | e -> Error e
```

## Showing and logging errors

- `Error.to_string` and `Error.pp` are for people. They include what the agent said, such as an excerpt of an HTTP error body.
- `Error.pp_safe` is for logs: the kind of error, codes, task ids and states, and no text that came from the agent or the transport, as such text may repeat message contents or credentials. The library's own logs use it.
