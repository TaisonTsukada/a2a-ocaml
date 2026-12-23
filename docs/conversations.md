# Conversations

The snippets assume `open A2a_client` and a `client`.

An agent groups the messages of a conversation by context id, and a task that asks for input continues when a message refers to it. `Conversation` keeps track of both:

```ocaml
let ( let* ) = Result.bind

let find_hotel () =
  let chat = Conversation.create ~timeout:60. client in
  let* chat, _hotels = Conversation.ask chat "Recommend hotels in Tokyo" in
  let* _chat, cheapest = Conversation.ask chat "Which one is the cheapest?" in
  Ok cheapest
```

`ask` returns the outcome, as `send_text_and_wait` does, and the conversation to go on with:

- The context id the agent assigned goes with every later message.
- While a task is `Input_required` or `Auth_required`, the next message continues it. Once a task is over, the next message starts a new one in the same context.
- A conversation is a plain value and `ask` does not change it. If the message was [not sent](error-handling.md#is-it-safe-to-send-again), ask again with the conversation you had. After any other error the agent may be working on it; see below.

## Answer the agent's questions

```ocaml
let rec talk chat text =
  let* chat, outcome = Conversation.ask chat text in
  match outcome with
  | Outcome.Input_required { status = { message; _ }; _ } ->
      Option.iter (fun m -> print_endline (Message.text m)) message;
      talk chat (read_line ())
  | outcome -> Ok outcome
```

## Continue later

Store the context id, and pass it when you create the conversation again:

```ocaml
let saved chat = Option.map Context_id.to_string (Conversation.context_id chat)
let resume id = Conversation.create ~context_id:(Context_id.of_string id) ~timeout:60. client
```

## Stream a turn

`Conversation.message` makes the next message and `Conversation.record` takes in its outcome, so any way of sending works:

```ocaml
let ask_streaming chat text ~on_event =
  let message = Conversation.message chat [ Part.text text ] in
  let* outcome = send_streaming_message client ~on_event message in
  Ok (Conversation.record chat outcome, outcome)
```

## After a timeout

When a turn ends in `Poll_timeout` or `Stream_ended`, the task may still be running. Asking again would start a second one. Wait for the first, and `record` how it ended:

```ocaml
let ask_patiently chat text =
  match Conversation.ask chat text with
  | Error (Poll_timeout { last_task = Some task } | Stream_ended { last_task = Some task }) -> (
      let* task = wait_for_task client ~timeout:600. task.id in
      match Outcome.of_task task with
      | Some outcome -> Ok (Conversation.record chat outcome, outcome)
      | None -> Error (Error.Poll_timeout { last_task = Some task }))
  | result -> result
```

## Without `Conversation`

`Task.follow_up_text task "…"` makes a message that continues a task, and `send_text` takes `~context_id` and `~task_id`.
