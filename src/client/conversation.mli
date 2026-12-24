(** Several turns with one agent. Keeps track of what each message has to
    refer to, so that the caller only sends text and reads outcomes:
    - the context id the agent assigned goes with every later message;
    - while a task waits for input or authorization, messages continue that
      task; once it is over, the next message starts a new one.

    A conversation is a plain value: {!ask} returns the conversation to go
    on with, and an earlier value can be used again. Do so after an error
    only if [Error.delivery_state] is [Not_sent]. For [Accepted task],
    recover the existing turn with {!resume}.

    {[
      let chat = Conversation.create ~timeout:60. client in
      let* chat, _hotels = Conversation.ask chat "Recommend hotels in Tokyo" in
      let* _chat, cheapest = Conversation.ask chat "Which one is the cheapest?" in
      ...
    ]} *)

open Types

type t

val create : ?poll:Client.Poll.t -> ?context_id:Context_id.t -> timeout:float -> Client.t -> t
(** [timeout] bounds each turn, as in {!Client.send_message_and_wait}. Pass
    [context_id] to go on with an earlier conversation. *)

val ask : t -> string -> (t * Lifecycle.Outcome.t, Error.t) result
(** Send a text and wait for the outcome. *)

val ask_parts : t -> Part.t list -> (t * Lifecycle.Outcome.t, Error.t) result

val resume : t -> Error.t -> (t * Lifecycle.Outcome.t, Error.t) result
(** Recover a turn of this conversation whose error carries [Accepted task] by polling that task
    and recording its outcome. Errors without a known task are returned. *)

val context_id : t -> Context_id.t option
(** [None] until the agent has assigned one. *)

val open_task : t -> Task.t option
(** The task waiting for input or authorization, which the next message
    continues. A direct [Message] answer clears the open task. *)

(** {1 Other ways of sending}

    {!ask_parts} is {!message}, {!Client.send_message_and_wait} and
    {!record}. Combine them yourself to stream a turn, or to record the task
    of a turn that failed once it has settled. *)

val message : t -> Part.t list -> Message.t
(** The next message of the conversation. *)

val record : t -> Lifecycle.Outcome.t -> t
(** The conversation after that outcome. *)
