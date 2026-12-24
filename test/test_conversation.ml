open A2a_client
module T = A2a_client_testing

let run = Test_client.run
let ok = Test_client.ok
let ctx = Context_id.of_string "ctx-1"
let task ?(context_id = ctx) id state = Task.make ~context_id ~id:(Task_id.of_string id) (Task_status.make state)

(* Answers with the given results in turn, and records the messages. *)
let scripted ~clock replies =
  let replies = ref replies and sent = ref [] in
  let agent =
    T.agent ~clock (fun req ->
        let open Yojson.Safe.Util in
        (match T.rpc_method req with
         | Some "SendMessage" ->
             let m = member "message" (T.params req) in
             sent := (to_string_option (member "contextId" m), to_string_option (member "taskId" m)) :: !sent
         | _ -> ());
        match !replies with
        | r :: rest -> replies := rest; r
        | [] -> Alcotest.fail "unexpected request")
  in
  (create ~clock ~transport:(T.transport agent) Test_client.endpoint, fun () -> List.rev !sent)

let answer t = T.Reply.send_message_response (Task t)
let refs = Alcotest.(list (pair (option string) (option string)))

let test_turns () =
  run @@ fun clock ->
  let client, sent =
    scripted ~clock
      [ answer (task "t-1" Completed); answer (task "t-2" Input_required);
        answer (task "t-2" Working); T.Reply.task (task "t-2" Completed); answer (task "t-3" Failed) ]
  in
  let chat = Conversation.create ~timeout:60. client in
  let ask name chat = ok name (Conversation.ask chat name) in
  let chat, _ = ask "one" chat in
  Alcotest.(check bool) "context known" true (Conversation.context_id chat = Some ctx);
  Alcotest.(check bool) "nothing open" true (Conversation.open_task chat = None);
  let chat, o = ask "two" chat in
  Alcotest.(check bool) "asks for input" true (match o with Outcome.Input_required _ -> true | _ -> false);
  Alcotest.(check bool) "open" true (Conversation.open_task chat <> None);
  let chat, _ = ask "three, polled" chat in
  let chat, _ = ask "four" chat in
  Alcotest.(check bool) "a failed task is over" true (Conversation.open_task chat = None);
  Alcotest.check refs "context and task of each message"
    [ (None, None); (Some "ctx-1", None); (Some "ctx-1", Some "t-2"); (Some "ctx-1", None) ]
    (sent ())

let test_immutable () =
  run @@ fun clock ->
  let client, sent =
    scripted ~clock
      [ T.Reply.error Internal_error "busy"; answer (task "t-1" Completed); answer (task "t-2" Completed) ]
  in
  let start = Conversation.create ~context_id:(Context_id.of_string "old") ~timeout:60. client in
  Test_client.expect_error "agent error" (fun _ -> true) (Conversation.ask start "x");
  ignore (ok "retry" (Conversation.ask start "x"));
  ignore (ok "from the start again" (Conversation.ask start "y"));
  Alcotest.check refs "start is unchanged" [ (Some "old", None); (Some "old", None); (Some "old", None) ] (sent ())

let test_message_outcome () =
  run @@ fun clock ->
  let client, _ = scripted ~clock [] in
  let chat = Conversation.create ~timeout:60. client in
  let waiting = Conversation.record chat (Option.get (Outcome.of_task (task "t-1" Auth_required))) in
  let new_ctx = Context_id.of_string "ctx-2" in
  let after = Conversation.record waiting
      (Outcome.of_message (Message.make ~role:Agent ~context_id:new_ctx [ Part.text "answer" ])) in
  let next = Conversation.message after [ Part.text "x" ] in
  Alcotest.(check bool) "the open task is cleared" true (next.task_id = None);
  Alcotest.(check bool) "context updated" true (next.context_id = Some new_ctx);
  let no_context = Task.make ~id:(Task_id.of_string "t-9") (Task_status.make Input_required) in
  let next = Conversation.message (Conversation.record after (Option.get (Outcome.of_task no_context))) [] in
  Alcotest.(check bool) "context kept when the task omits it" true (next.context_id = Some new_ctx)

let tests =
  [ ("context and task ids", `Quick, test_turns); ("immutable", `Quick, test_immutable);
    ("direct answers", `Quick, test_message_outcome) ]
