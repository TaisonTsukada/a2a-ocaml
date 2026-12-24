(** A2A (Agent2Agent) protocol client for OCaml 5 / Eio.

    Speaks protocol 1.0 over the JSON-RPC and HTTP+JSON (REST) bindings,
    and 0.3 over JSON-RPC with agents that have not moved to 1.0; the
    version and binding are negotiated from the Agent Card by {!connect}.

    {[
      open A2a_client

      let () =
        match
          with_client "http://localhost:9999" @@ fun client ->
          send_text_and_wait client ~timeout:60. "Hello"
        with
        | Ok (Outcome.Message m) -> print_endline (Message.text m)
        | Ok (Outcome.Completed task) ->
            List.iter (fun a -> print_endline (Artifact.text a)) task.artifacts
        | Ok _ -> prerr_endline "the task did not complete"
        | Error e -> prerr_endline (Error.to_string e)
    ]} *)

(** {1 Data model} *)

module Types = Types

include module type of struct
  include Types
end

(** {1 Supporting modules} *)

module Protocol_version = Protocol_version
module Protocol_binding = Protocol_binding
module Protocol = Protocol
module Error = Error
module Transport = Transport
module Lifecycle = Lifecycle
module Outcome = Lifecycle.Outcome
module Codec = Codec
module Codec_v0_3 = Codec_v0_3

(** {1 Connecting}

    From the simplest to the most configurable; every way gives the same
    {!t}:
    - {!with_client}: one agent, no Eio in your code;
    - {!Runtime}: several agents, no Eio in your code;
    - {!connect_env}: in a program that runs Eio;
    - {!connect}: with your own clock and {!Transport.t};
    - {!create}: without an Agent Card. *)

include module type of struct
  include Entry
end

(** {1 Client} *)

include module type of struct
  include Client
end

(** {1 Several turns} *)

module Conversation = Conversation
