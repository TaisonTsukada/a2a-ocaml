include Opaque_id.Make ()

let generate () = of_string (Id.uuid_v4 ())
