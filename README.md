# a2a-ocaml — OCaml SDK for the A2A Protocol

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![opam](https://img.shields.io/opam/v/a2a-client.svg)](https://opam.ocaml.org/packages/a2a-client/)
[![A2A](https://img.shields.io/badge/A2A-v1.0%20%7C%20v0.3-green.svg)](https://github.com/a2aproject/A2A/blob/v1.0.1/docs/specification.md)
![OCaml](https://img.shields.io/badge/OCaml-%E2%89%A5%205.2-orange.svg)

A type-safe OCaml SDK and client library for the [Agent2Agent (A2A) Protocol](https://github.com/a2aproject/A2A), for connecting OCaml applications to AI agents.

Built for OCaml 5 with [Eio](https://github.com/ocaml-multicore/eio) and [cohttp-eio](https://github.com/mirage/ocaml-cohttp), it supports A2A **v1.0** over JSON-RPC and HTTP+JSON (REST), A2A **v0.3** over JSON-RPC, and Server-Sent Events (SSE) streaming. The protocol version and binding are negotiated from the Agent Card, so your application uses the same OCaml API with either version.

[Quick start](#quick-start) · [Package & documentation](https://ocaml.org/p/a2a-client/latest) · [Guides](#guides) · [Changelog](CHANGES.md) · [Examples](examples/a2a_cli.ml)

## Features

- **All A2A v1.0 operations**: `SendMessage`, `SendStreamingMessage`, `GetTask`, `ListTasks`, `CancelTask`, `SubscribeToTask`, the four push notification config operations and `GetExtendedAgentCard`.
- **Two bindings**: JSON-RPC 2.0 and HTTP+JSON (REST), with the same API. REST errors (`google.rpc.Status`) map to the same error codes as JSON-RPC errors.
- **Backward compatible with v0.3**: the same operations against v0.3 agents (`message/send`, `tasks/pushNotificationConfig/set`, `agent/getAuthenticatedExtendedCard`, …), with the same types and results.
- **Agent discovery**: fetches `/.well-known/agent-card.json` (v1.0 or v0.3 layout) and picks the interface, binding and protocol version, including its `tenant`.
- **Typed data model**: records for `AgentCard`, `Message`, `Part`, `Task`, `Artifact` and the streaming events, and variants for `TaskState`, `Role`, `Part` content and error codes.
- **No exceptions on bad input**: every operation returns a `result`. Malformed JSON, schema violations and mismatched JSON-RPC ids become `Error`s that include the JSON path of the problem.
- **Incremental SSE streaming**: each event reaches your callback as soon as it arrives, whatever the TCP chunking. Status and artifact updates are folded into a final `Task`.
- **Stream resumption**: an optional reconnect policy, with limits on attempts and time, re-attaches a broken stream with `SubscribeToTask` (sending `Last-Event-ID`), with backoff, and falls back to `GetTask` if the task ended meanwhile.
- **Safe recovery**: operations that can change agent state are never silently repeated after an ambiguous network failure. Delivery state and known tasks remain available on errors.
- **Connection reuse**: `Transport.pooled` keeps HTTP/1.1 connections alive between requests, scoped to an Eio `Switch`.
- **Conversations**: `Conversation` carries the context and task ids from one turn to the next.
- **Task lifecycle helpers**: an `Outcome` variant (`Completed`, `Failed`, `Input_required`, …), bounded polling with backoff, and follow-up messages that keep the `taskId` and `contextId`.
- **HTTPS out of the box**: certificates are checked against the system's trust store.
- **Eio inside, optional outside**: `with_client` runs the event loop for you, `connect_env` fits into an Eio program. Timeouts, cancellation and guaranteed connection cleanup use `Switch`. No Lwt or Async.
- **Pluggable transport**: the HTTP layer is a single function type, so you can reuse your own HTTP stack or a mock.
- **Careful with secrets**: connections discovered through `connect` and the entry points stay on the original origin unless explicitly trusted. Logs contain only origins, operation names, request ids and safe error summaries.

## Installation

Install from the opam repository:

```sh
opam update
opam install a2a-client
```

To try the development version, pin it from GitHub: `opam pin add a2a-client https://github.com/TaisonTsukada/a2a-ocaml.git`. To install from a local checkout, run `opam install .` in the repository root.

Then add the library to your `dune` file:

```dune
(executable
 (name main)
 (libraries a2a-client))
```

**Requirements:** OCaml ≥ 5.2, eio ≥ 1.6, cohttp-eio ≥ 6.2.1, yojson ≥ 3.0.

## Quick start

```ocaml
open A2a_client

let () =
  match
    with_client "http://localhost:9999" @@ fun client ->
    send_text_and_wait client ~timeout:60. "Hello"
  with
  | Ok (Message m) -> print_endline (Message.text m)
  | Ok (Completed task) -> List.iter (fun a -> print_endline (Artifact.text a)) task.artifacts
  | Ok (Input_required task) ->
      Option.iter (fun m -> print_endline ("The agent asks: " ^ Message.text m)) task.status.message
  | Ok (Failed _ | Rejected _ | Canceled _ | Auth_required _) -> prerr_endline "not completed"
  | Error e -> prerr_endline (Error.to_string e)
```

To try it, start the sample agent of this repository with `dune exec examples/echo_agent.exe`. The program then prints `You said: Hello`.

`with_client` reads the Agent Card from `<url>/.well-known/agent-card.json`, chooses the protocol version and binding (see [below](#protocol-versions-and-bindings)), and closes every connection at the end. `send_text_and_wait` sends the text and, if the agent starts a task, waits until the task is over or needs input.

In a program that already uses Eio, connect with `connect_env env url` instead.

## Guides

- [Getting started](docs/getting-started.md): ways to connect, several agents
- [Sending messages](docs/sending-messages.md): waiting, files and data, existing tasks, push notifications
- [Conversations](docs/conversations.md): several turns, answering the agent's questions
- [Streaming](docs/streaming.md): progress, relaying events, resuming broken streams
- [Error handling](docs/error-handling.md): every error, and when it is safe to retry
- [Running in production](docs/production.md): credentials, timeouts, HTTPS, connection reuse, logging
- [Custom transports](docs/custom-transport.md): your own HTTP stack or TLS setup, and testing

## Protocol versions and bindings

The client speaks A2A 1.0 over JSON-RPC and HTTP+JSON (REST), and A2A 0.3 over JSON-RPC. The version and binding only change the wire format; requests, results and errors use the same OCaml types, so the code above works with all of them.

`connect` (and `of_agent_card`) picks the first interface in the Agent Card for protocol 1.x whose binding is `JSONRPC` or `HTTP+JSON`; the card's order is the agent's preference. If the card has none, it picks the first `JSONRPC` interface for 0.3.x. Cards in the v0.3 layout (`url`, `preferredTransport`, `additionalInterfaces`, `protocolVersion`) are read as well. Other versions and bindings (gRPC) are never used; the call fails with `No_compatible_interface`.

```ocaml
let show client =
  match A2a_client.version client with
  | V1_0 -> print_endline "talking A2A 1.0"
  | V0_3 -> print_endline "talking A2A 0.3"

(* Only accept 1.0, or only use JSON-RPC: *)
let only_1_0 url f = with_client ~protocol_version:V1_0 url f
let only_jsonrpc url f = with_client ~bindings:[ Jsonrpc ] url f

(* A known endpoint, no Agent Card: *)
let rest ~clock ~transport endpoint = create ~protocol:(V1_0 Http_json) ~clock ~transport endpoint
```

With HTTP+JSON, operations map to resource paths under the endpoint (`POST /message:send`, `GET /tasks/{id}`, `GET /tasks?status=…`, `POST /tasks/{id}:cancel`, …), prefixed with `/{tenant}` when a tenant is set. Bodies use `application/a2a+json`. Errors are `google.rpc.Status` objects; the `reason` of their `google.rpc.ErrorInfo` detail (`TASK_NOT_FOUND`, …) gives the error code.

With protocol 0.3:

- the methods are `message/send`, `message/stream`, `tasks/get`, `tasks/cancel` and `tasks/resubscribe`;
- `return_immediately` is sent as `blocking` (its negation);
- extensions go in both `A2A-Extensions` and `X-A2A-Extensions`;
- `tenant` is not sent, because 0.3 has no such field;
- the media type of text and data parts is not sent, because 0.3 has no field for it;
- non-object data parts are wrapped as `{"value": …}` with metadata `data_part_compat: true`, the convention of the official SDKs. They are unwrapped on the way back;
- push notification configs use the 0.3 layout (`pushNotificationConfig` nested, `authentication.schemes`), and are listed without pagination;
- `list_tasks` is not available.

### Extended Agent Card

An agent may show more (skills, interfaces) to authenticated clients. `get_extended_agent_card client ()` fetches that card with the client's `auth`, and `with_agent_card client card` is the same client checking capabilities against it. If the client's card does not declare `capabilities.extendedAgentCard` (`supportsAuthenticatedExtendedCard` in 0.3), the call fails locally with `Unsupported_capability`.

## Protocol compatibility

| | |
| --- | --- |
| Protocol | A2A **1.0**: [specification v1.0.1](https://github.com/a2aproject/A2A/blob/v1.0.1/docs/specification.md), [`a2a.proto`](https://github.com/a2aproject/A2A/blob/v1.0.1/specification/a2a.proto) (`lf.a2a.v1`) |
| Backward compatibility | A2A **0.3**: [specification v0.3.0](https://github.com/a2aproject/A2A/blob/v0.3.0/docs/specification.md), [JSON schema](https://github.com/a2aproject/A2A/blob/v0.3.0/specification/json/a2a.json) |
| Bindings | 1.0: JSON-RPC 2.0 and HTTP+JSON (REST). 0.3: JSON-RPC 2.0. Both stream with Server-Sent Events |
| Wire format | 1.0: ProtoJSON (camelCase fields, `TASK_STATE_*` / `ROLE_*` enum names, oneofs discriminated by member name). 0.3: `kind`-tagged objects and lowercase enums (`working`, `input-required`, `user`) |
| Older versions | v0.2 and earlier are not supported. Agents that only offer them get `No_compatible_interface`; the client never falls back to a version it does not implement (spec §3.6.3) |

These choices follow the official SDKs:

- **Decoding:** unknown fields are ignored and absent scalars take their default value, as in ProtoJSON. The fields the client depends on are required: task `id` and `status.state`, event `taskId`, an interface's `url`, a push config's `taskId` and `url`, exactly one kind of `Part` content, and exactly one payload in `SendMessageResponse` and `StreamResponse`.
- **Absence in the types:** values whose absence means something are decoded into the type, never kept as `""`: a missing `messageId` or `contextId` is `None`, the last page has `next_page_token = None`, capabilities a card does not declare are `false`, and interface bindings and versions are `Known` values or `Unknown` text (for example `Unknown "GRPC"`). URLs are `Uri.t`.
- **Enums:** in 1.0, both enum names and enum numbers are accepted. In 0.3, the state `unknown` maps to `Unspecified`.
- **0.3 leniency:** a missing `kind` is inferred from the fields. A timestamp without a time zone is read as UTC; one that cannot be parsed is dropped instead of failing the event. `final` on status updates is ignored, because the end of a stream follows from the task state, as in 1.0. A v0.3 `OAuthFlows` with several flows keeps the first, in the order authorization code, client credentials, implicit, password.
- **SSE event types:** SSE events of types other than `message` or `error` are ignored. The payload of an `event: error` is decoded as a JSON-RPC error, or with REST as a `google.rpc.Status`.
- **Non-SSE replies:** if a streaming request gets a JSON reply, the client treats it as a single response. This is usually an error raised before the stream started.
- **REST requests:** like the official SDKs, `POST` bodies carry the whole request message (path parameters included) and `GET`/`DELETE` send the remaining fields as camelCase query parameters. `SubscribeToTask` uses `POST /tasks/{id}:subscribe`.

## Module overview

| Module | Purpose |
| --- | --- |
| `A2a_client` | Client operations, discovery and polling. Also re-exports the data model |
| `Types` | Protocol data model |
| `Codec` | JSON conversion for the 1.0 wire format; Agent Cards in either layout |
| `Codec_v0_3` | JSON conversion for the 0.3 wire format |
| `Protocol_version` | `V1_0` / `V0_3` |
| `Protocol_binding` | `Jsonrpc` / `Http_json` |
| `Protocol` | A supported version and binding pair: `V1_0 Jsonrpc`, `V1_0 Http_json`, `V0_3` |
| `Runtime` | Several agents without using Eio yourself |
| `Conversation` | Several turns with one agent |
| `Push_notification` | Webhooks for task updates |
| `Task_id`, `Context_id`, `Message_id` | Identifiers |
| `Transport` | HTTP abstraction, the cohttp-eio implementations (`direct`, `cohttp`, `pooled`) and `system_tls` |
| `Lifecycle` | `Outcome` classification and folding stream events into a task |
| `Error` | Error type and A2A error codes |
| `A2a_client_testing` | Scripted agent for tests (library `a2a-client.testing`) |

The API reference is generated from the `.mli` files with `dune build @doc`.

## Examples

[`examples/quick_start.ml`](examples/quick_start.ml) is the program above, and [`examples/echo_agent.ml`](examples/echo_agent.ml) an agent to run it against. [`examples/a2a_cli.ml`](examples/a2a_cli.ml) is a small command-line client:

```sh
dune exec examples/a2a_cli.exe -- http://localhost:9999 send   "Hello"
dune exec examples/a2a_cli.exe -- http://localhost:9999 wait   "Research this company"
dune exec examples/a2a_cli.exe -- http://localhost:9999 stream "Write a report"
dune exec examples/a2a_cli.exe -- http://localhost:9999 get    TASK_ID
A2A_TOKEN=... dune exec examples/a2a_cli.exe -- http://localhost:9999 cancel TASK_ID
dune exec examples/a2a_cli.exe -- http://localhost:9999 list   CONTEXT_ID   # or - for all
```

## Limitations

Not supported yet:

- the gRPC binding, and the HTTP+JSON binding of protocol 0.3
- Agent Card signature (JWS) verification; `signatures` are parsed but not checked
- HTTP caching of Agent Cards
- receiving push notifications (that is your HTTP server's job)
- HTTP/2, and proxies with `Transport.pooled`
- A2A v0.2 and earlier
- server-side components (agent executor, task store); this is a client library

## License

[MIT](LICENSE)
