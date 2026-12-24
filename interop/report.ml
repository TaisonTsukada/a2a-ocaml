open A2a_client

let failures = ref 0

let check name cond detail =
  if cond then Printf.printf "PASS  %s\n%!" name
  else begin
    incr failures;
    Printf.printf "FAIL  %s: %s\n%!" name detail
  end

let err = Error.to_string

let describe = function
  | Outcome.Message m -> "message: " ^ Message.text m
  | o -> (
      match Outcome.task o with
      | Some t -> Printf.sprintf "task %s %s" (Task_id.to_string t.id) (Task_state.to_string t.status.state)
      | None -> "?")

let check_conversation ?bindings base =
  let ( let* ) = Result.bind in
  let result =
    with_client ?bindings base @@ fun client ->
    let label = "[" ^ Protocol_binding.to_string (binding client) ^ "] Conversation" in
    let chat = Conversation.create ~timeout:20. client in
    let* chat, first = Conversation.ask chat "input" in
    match first with
    | Outcome.Input_required task ->
        check (label ^ " waits for input") (Conversation.open_task chat <> None) "";
        let* chat, next = Conversation.ask chat "work follow-up" in
        (match next with
         | Outcome.Completed completed ->
             check (label ^ " continues the task")
               (Task_id.equal task.id completed.id && Conversation.open_task chat = None) "";
             let* chat, third = Conversation.ask chat "work next turn" in
             check (label ^ " starts a new task in the same context")
               (match third with
                | Outcome.Completed next -> not (Task_id.equal task.id next.id)
                    && Conversation.context_id chat = task.context_id
                | _ -> false) "";
             Ok ()
         | other -> check label false (describe other); Ok ())
    | other -> check label false (describe other); Ok ()
  in
  match result with
  | Ok () -> ()
  | Error e -> check "with_client conversation" false (err e)

let finish () =
  if !failures > 0 then begin
    Printf.printf "%d check(s) failed\n" !failures;
    exit 1
  end
  else print_endline "all interop checks passed"
