module type S = sig
  type t

  val of_string : string -> t
  (** Raises [Invalid_argument] for an empty id. *)

  val of_string_opt : string -> t option
  val to_string : t -> string
  val equal : t -> t -> bool
  val compare : t -> t -> int
  val pp : Format.formatter -> t -> unit
end

module Make () : S = struct
  type t = string

  let of_string_opt s = if s = "" then None else Some s
  let of_string s =
    match of_string_opt s with
    | Some id -> id
    | None -> invalid_arg "an A2A id must not be empty"
  let to_string s = s
  let equal = String.equal
  let compare = String.compare
  let pp = Format.pp_print_string
end
