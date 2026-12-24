let parse_url s =
  let uri = Uri.of_string (String.trim s) in
  let scheme = Option.map String.lowercase_ascii (Uri.scheme uri) in
  match (scheme, Uri.host uri) with
  | Some ("http" | "https"), Some host when host <> "" -> Ok (Uri.with_scheme uri scheme)
  | Some ("http" | "https"), _ -> Error (Error.Invalid_url "it has no host")
  | _ ->
      (* Not repeated in the message: it may contain credentials. *)
      Error (Error.Invalid_url "it must start with http:// or https://, e.g. http://localhost:9999")

let connect_url ?scope ?config ?auth ?card_auth ?card_headers ?headers ?extensions ?timeout ?stream_idle_timeout
    ?max_response_size ?reconnect ?protocol_version ?bindings ?rewrite_endpoint ?trust_endpoint
    ~clock ~transport url =
  Result.bind (parse_url url) @@ fun uri ->
  Client.connect ?scope ?config ?auth ?card_auth ?card_headers ?headers ?extensions ?timeout ?stream_idle_timeout
    ?max_response_size ?reconnect ?protocol_version ?bindings ?rewrite_endpoint ?trust_endpoint
    ~clock ~transport uri

let https = Transport.system_tls

let connect_env ?sw ?config ?auth ?card_auth ?card_headers ?headers ?extensions ?timeout ?stream_idle_timeout
    ?max_response_size ?reconnect ?protocol_version ?bindings ?rewrite_endpoint ?trust_endpoint env
    url =
  let clock = Eio.Stdenv.mono_clock env and net = Eio.Stdenv.net env in
  let transport =
    match sw with
    | None -> Transport.cohttp ~https net
    | Some sw -> Transport.pooled ~https ~sw ~clock net
  in
  connect_url ?scope:sw ?config ?auth ?card_auth ?card_headers ?headers ?extensions ?timeout ?stream_idle_timeout
    ?max_response_size ?reconnect ?protocol_version ?bindings ?rewrite_endpoint ?trust_endpoint
    ~clock ~transport url

module Runtime = struct
  type t = { scope : Eio.Switch.t; clock : Eio.Time.Mono.ty Eio.Resource.t; transport : Transport.t }

  let run f =
    Eio_main.run @@ fun env ->
    Eio.Switch.run @@ fun sw ->
    let clock = Eio.Stdenv.mono_clock env in
    let transport = Transport.pooled ~https ~sw ~clock (Eio.Stdenv.net env) in
    f { scope = sw; clock = (clock :> Eio.Time.Mono.ty Eio.Resource.t); transport }

  let connect ?config ?auth ?card_auth ?card_headers ?headers ?extensions ?timeout ?stream_idle_timeout
      ?max_response_size ?reconnect ?protocol_version ?bindings ?rewrite_endpoint ?trust_endpoint t
      url =
    connect_url ~scope:t.scope ?config ?auth ?card_auth ?card_headers ?headers ?extensions ?timeout ?stream_idle_timeout
      ?max_response_size ?reconnect ?protocol_version ?bindings ?rewrite_endpoint ?trust_endpoint
      ~clock:t.clock ~transport:t.transport url

  let all t fs =
    Eio.Switch.check t.scope;
    Eio.Fiber.List.map (fun f -> f ()) fs
end

let with_client ?config ?auth ?card_auth ?card_headers ?headers ?extensions ?timeout ?stream_idle_timeout
    ?max_response_size ?reconnect ?protocol_version ?bindings ?rewrite_endpoint ?trust_endpoint url
    f =
  Runtime.run @@ fun runtime ->
  Result.bind
    (Runtime.connect ?config ?auth ?card_auth ?card_headers ?headers ?extensions ?timeout ?stream_idle_timeout
       ?max_response_size ?reconnect ?protocol_version ?bindings ?rewrite_endpoint ?trust_endpoint
       runtime url)
    f
