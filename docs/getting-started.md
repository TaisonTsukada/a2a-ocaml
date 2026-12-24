# Getting started

## Run the example

The repository contains a small agent to talk to. In a checkout, with the dependencies installed (`opam install . --deps-only --with-test`):

```sh
dune exec examples/echo_agent.exe &
dune exec examples/quick_start.exe
# You said: Hello
```

## In your own project

```sh
opam install a2a-client
```

```dune
(executable
 (name main)
 (libraries a2a-client))
```

Put the [quick start](../README.md#quick-start) in `main.ml`, and run it with `dune exec ./main.exe`.

## Ways to connect

All of them give the same `A2a_client.t`, so the rest of the documentation applies to each.

| Function | For | Clock and transport |
| --- | --- | --- |
| `with_client url f` | a program that does not use Eio, one agent | chosen for you, connections reused |
| `Runtime.run`, `Runtime.connect` | the same, several agents | chosen for you, connections reused |
| `connect_env env url` | a program that runs Eio | from `env`; reused if you pass `~sw` |
| `connect ~clock ~transport uri` | your own [transport](custom-transport.md) | yours |
| `create ~clock ~transport endpoint` | an endpoint you know, without an Agent Card | yours |

All but `create` read the Agent Card from `<url>/.well-known/agent-card.json` and choose the protocol version and binding from it. They take the same optional arguments; see [Running in production](production.md).

### Several agents

```ocaml
let ask_both question =
  Runtime.run @@ fun runtime ->
  let ask url () =
    match Runtime.connect runtime url with
    | Error e -> Error e
    | Ok client -> send_text_and_wait client ~timeout:60. question
  in
  Runtime.all runtime [ ask "http://localhost:9999"; ask "http://localhost:9998" ]
```

`Runtime.all` runs the functions concurrently and returns their results in order.

`with_client` and `Runtime.run` start an event loop and stop it when their function returns, so a client must not be kept for later. They cannot be called where an Eio loop is already running; use `connect_env` there.

### In an Eio program

```ocaml
let main () =
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  match connect_env ~sw env "https://agent.example.com" with
  | Error e -> prerr_endline (Error.to_string e)
  | Ok client -> ignore (send_text client "Hello")
```

Add `eio_main` to `libraries` for this one. Next: [sending messages](sending-messages.md).
