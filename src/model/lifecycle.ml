open Types

module Outcome = struct
  type t =
    | Message of Message.t
    | Completed of Task.t
    | Failed of Task.t
    | Canceled of Task.t
    | Rejected of Task.t
    | Input_required of Task.t
    | Auth_required of Task.t

  let of_message m = Message m

  let of_task (t : Task.t) =
    match t.status.state with
    | Completed -> Some (Completed t)
    | Failed -> Some (Failed t)
    | Canceled -> Some (Canceled t)
    | Rejected -> Some (Rejected t)
    | Input_required -> Some (Input_required t)
    | Auth_required -> Some (Auth_required t)
    | Submitted | Working | Unspecified -> None

  let of_send_message_response : Send_message_response.t -> t option = function
    | Message m -> Some (Message m)
    | Task t -> of_task t

  let task = function
    | Message _ -> None
    | Completed t | Failed t | Canceled t | Rejected t | Input_required t
    | Auth_required t ->
        Some t

  let is_final = function
    | Message _ | Completed _ | Failed _ | Canceled _ | Rejected _ -> true
    | Input_required _ | Auth_required _ -> false
end

let apply current ev = Task_fold.(task (apply (of_task_opt current) ev))
