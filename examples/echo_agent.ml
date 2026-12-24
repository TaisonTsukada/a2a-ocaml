(* A minimal A2A 1.0 agent (JSON-RPC) to try the client against. It
   answers every message with a completed task that repeats the text.

   For illustration only: this library has no server API, and the agent
   keeps no tasks. *)

open A2a_client

let card port : Yojson.Safe.t =
  let strings l = `List (List.map (fun s -> `String s) l) in
  `Assoc
    [ ("name", `String "Echo agent"); ("description", `String "Repeats what you say");
      ("version", `String "1.0.0");
      ("supportedInterfaces",
        `List
          [ `Assoc
              [ ("url", `String (Printf.sprintf "http://localhost:%d/" port));
                ("protocolBinding", `String "JSONRPC"); ("protocolVersion", `String "1.0") ] ]);
      ("capabilities", `Assoc [ ("streaming", `Bool true) ]);
      ("defaultInputModes", strings [ "text/plain" ]); ("defaultOutputModes", strings [ "text/plain" ]);
      ("skills", `List []) ]

let answer (message : Message.t) =
  let new_id () = Message_id.(to_string (generate ())) in
  let context_id = Option.value message.context_id ~default:(Context_id.of_string (new_id ())) in
  Task.make ~context_id ~id:(Task_id.of_string (new_id ())) (Task_status.make Completed)
    ~artifacts:[ Artifact.make ~artifact_id:"echo" [ Part.text ("You said: " ^ Message.text message) ] ]

let respond ?(content_type = "application/json") body =
  Cohttp_eio.Server.respond_string ~status:`OK ~body
    ~headers:(Http.Header.of_list [ ("content-type", content_type) ]) ()

let rpc body =
  let request = Yojson.Safe.from_string body in
  let reply member : string =
    Yojson.Safe.to_string (`Assoc [ ("jsonrpc", `String "2.0"); ("id", request |> Yojson.Safe.Util.member "id"); member ])
  in
  let task () =
    match Codec.decode_json Codec.message (request |> Yojson.Safe.Util.member "params" |> Yojson.Safe.Util.member "message") with
    | Ok message -> answer message
    | Error e -> failwith e
  in
  match Yojson.Safe.Util.(to_string (member "method" request)) with
  | "SendMessage" -> respond (reply ("result", Codec.send_message_response_to_json (Task (task ()))))
  | "SendStreamingMessage" ->
      let event = reply ("result", Codec.stream_response_to_json (Task (task ()))) in
      respond ~content_type:"text/event-stream" ("data: " ^ event ^ "\n\n")
  | _ ->
      let code = Error.Code.to_int Unsupported_operation in
      respond (reply ("error", `Assoc [ ("code", `Int code); ("message", `String "not supported") ]))

let () =
  let port = if Array.length Sys.argv > 1 then int_of_string Sys.argv.(1) else 9999 in
  let callback _ request body =
    match Http.Request.resource request with
    | "/.well-known/agent-card.json" -> respond (Yojson.Safe.to_string (card port))
    | _ -> rpc (Eio.Buf_read.(parse_exn take_all) body ~max_size:1_000_000)
  in
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  let address = `Tcp (Eio.Net.Ipaddr.V4.loopback, port) in
  let socket = Eio.Net.listen ~sw ~backlog:16 ~reuse_addr:true (Eio.Stdenv.net env) address in
  Printf.printf "Echo agent on http://localhost:%d\n%!" port;
  Cohttp_eio.Server.run socket (Cohttp_eio.Server.make ~callback ())
    ~on_error:(fun e -> prerr_endline (Printexc.to_string e))
