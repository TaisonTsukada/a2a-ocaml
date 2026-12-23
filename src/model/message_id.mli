(** Identifies a message. Chosen by its sender. *)

include Opaque_id.S

val generate : unit -> t
(** A new random (UUID v4) id. *)
