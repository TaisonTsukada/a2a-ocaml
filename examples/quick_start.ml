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
