open Types

let ( let* ) = Result.bind

type t = {
  client : Client.t;
  timeout : float;
  poll : Client.Poll.t option;
  context_id : Context_id.t option;
  open_task : Task.t option;
}

let create ?poll ?context_id ~timeout client =
  { client; timeout; poll; context_id; open_task = None }

let context_id t = t.context_id
let open_task t = t.open_task

let message t parts =
  match t.open_task with
  | Some task -> Task.follow_up task parts
  | None -> Message.user ?context_id:t.context_id parts

let or_else old = function Some _ as x -> x | None -> old

let record t (outcome : Lifecycle.Outcome.t) =
  match outcome with
  | Message m -> { t with context_id = or_else t.context_id m.context_id; open_task = None }
  | Input_required task | Auth_required task ->
      let context_id = or_else t.context_id task.context_id in
      { t with context_id; open_task = Some { task with context_id } }
  | Completed task | Failed task | Canceled task | Rejected task ->
      { t with context_id = or_else t.context_id task.context_id; open_task = None }

let ask_parts t parts =
  let* outcome =
    Client.send_message_and_wait t.client ?poll:t.poll ~timeout:t.timeout (message t parts)
  in
  Ok (record t outcome, outcome)

let ask t text = ask_parts t [ Part.text text ]

let resume t error =
  match Error.delivery_state error with
  | Error.Not_sent | Possibly_sent -> Error error
  | Accepted previous ->
      let settled =
        Client.wait_for_task t.client ?poll:t.poll ~timeout:t.timeout previous.id
      in
      let* task = Result.map_error (fun e ->
          let delivery = match Error.delivery_state e with
            | Accepted _ as delivery -> delivery
            | _ -> Error.Accepted previous
          in
          Error.with_delivery ?message_id:(Error.message_id error) delivery e) settled in
      match Lifecycle.Outcome.of_task task with
      | Some outcome -> Ok (record t outcome, outcome)
      | None -> Error (Error.Poll_timeout { last_task = Some task })
