type connection = [ Eio.Flow.two_way_ty | Eio.Resource.close_ty ] Eio.Resource.t

let seed_rng () =
  match Mirage_crypto_rng.default_generator () with
  | _ -> ()  (* the application chose one *)
  | exception Mirage_crypto_rng.No_default_generator -> Mirage_crypto_rng_unix.use_default ()

(* What the certificate must be valid for. Never "nothing": tls would then
   accept a trusted certificate of any host. *)
let peer uri =
  match Uri.host uri with
  | None | Some "" -> failwith "TLS: the URL has no host"
  | Some host -> (
      let unbracketed =
        let n = String.length host in
        if n > 2 && host.[0] = '[' && host.[n - 1] = ']' then String.sub host 1 (n - 2) else host
      in
      match Ipaddr.of_string unbracketed with
      | Ok ip -> `Ip ip
      | Error _ -> (
          match Result.bind (Domain_name.of_string host) Domain_name.host with
          | Ok name -> `Host name
          | Error (`Msg m) -> failwith ("TLS: invalid host name: " ^ m)))

let wrap ~authenticator () =
  let lock = Mutex.create () and config = ref None in
  let config () =
    Mutex.protect lock @@ fun () ->
    match !config with
    | Some c -> c
    | None ->
        seed_rng ();
        let c =
          match Tls.Config.client ~authenticator:(authenticator ()) () with
          | Ok c -> c
          | Error (`Msg m) -> failwith ("TLS: " ^ m)
        in
        config := Some c;
        c
  in
  fun uri (flow : connection) ->
    let peer = peer uri in
    let config = config () in
    let flow =
      match peer with
      | `Host host -> Tls_eio.client_of_flow config ~host flow
      | `Ip ip -> Tls_eio.client_of_flow config ~ip flow
    in
    (flow :> connection)

let system =
  wrap () ~authenticator:(fun () ->
      match Ca_certs.authenticator () with
      | Ok a -> a
      | Error (`Msg m) -> failwith ("TLS: cannot load the system's CA certificates: " ^ m))
