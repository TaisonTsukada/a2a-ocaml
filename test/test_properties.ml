open A2a_client
module Sse = A2a_client__Sse
module G = QCheck2.Gen

(* Its name in QCheck2 depends on the version. *)
let element l = G.map (List.nth l) (G.int_bound (List.length l - 1))

let test ?(count = 300) name gen law = QCheck_alcotest.to_alcotest (QCheck2.Test.make ~count ~name gen law)

(* Text that is valid in JSON, including characters that need escaping. *)
let text = G.(string_size (0 -- 12) ~gen:(oneof [ printable; element [ '"'; '\\'; '\n'; '\r'; '\t' ] ]))
let name = G.(string_size (1 -- 8) ~gen:(char_range 'a' 'z'))
let small gen = G.(list_size (0 -- 4) gen)

let json =
  element
    Yojson.Safe.[ (`Null : t); `Bool true; `Int 42; `String "s"; `List [ `Int 1; `Null ]; `Assoc [ ("k", `String "v") ] ]

let metadata = G.(option (map (fun v -> [ ("m", v) ]) json))

let part =
  let open G in
  let* content =
    oneof
      [ map (fun s -> Part.Text s) text; map (fun s -> Part.Raw s) (string_size (0 -- 9));
        map (fun s -> Part.Url (Uri.of_string ("https://example.com/" ^ s))) name;
        map (fun j -> Part.Data j) json ]
  in
  let* metadata = metadata and* filename = option name and* media_type = option name in
  return { Part.content; metadata; filename; media_type }

let task_id = G.map Task_id.of_string name
let context_id = G.map Context_id.of_string name
let message_id = G.map Message_id.of_string (element [ "m1"; "m2"; "m3"; "m4" ])

let message =
  let open G in
  let id = task_id in
  let* message_id = option message_id and* context_id = option context_id and* task_id = option task_id in
  let* role = element [ Role.User; Agent ] and* parts = small part and* metadata = metadata in
  let* extensions = small name and* reference_task_ids = small id in
  return { Message.message_id; context_id; task_id; role; parts; metadata; extensions; reference_task_ids }

let status =
  let open G in
  let* state = element Task_state.all and* message = option message in
  let* timestamp = option (map (fun s -> Option.get (Ptime.of_float_s (float_of_int s))) (0 -- 2_000_000_000)) in
  return { Task_status.state; message; timestamp }

let artifact =
  let open G in
  let* artifact_id = element [ "a"; "b"; "c" ] and* title = option name and* description = option name in
  let* parts = small part and* metadata = metadata and* extensions = small name in
  return { Artifact.artifact_id; name = title; description; parts; metadata; extensions }

let task_with id =
  let open G in
  let* id = id and* context_id = option context_id and* status = status in
  let* artifacts = small artifact and* history = small message and* metadata = metadata in
  return { Task.id; context_id; status; artifacts; history; metadata }

let status_update id =
  let open G in
  let* task_id = id and* context_id = option context_id and* status = status and* metadata = metadata in
  return (Stream_response.Status_update { task_id; context_id; status; metadata })

let artifact_update id =
  let open G in
  let* task_id = id and* context_id = option context_id and* artifact = artifact in
  let* append = bool and* last_chunk = bool and* metadata = metadata in
  return (Stream_response.Artifact_update { task_id; context_id; artifact; append; last_chunk; metadata })

let event =
  G.oneof
    [ G.map (fun t -> Stream_response.Task t) (task_with task_id);
      G.map (fun m -> Stream_response.Message m) message; status_update task_id; artifact_update task_id ]

let through_text to_json decoder v =
  Codec.decode_string decoder (Yojson.Safe.to_string (to_json v)) = Ok v

let codec_round_trip =
  test "1.0 codec round trip" event (through_text Codec.stream_response_to_json Codec.stream_response)

(* 0.3 has file names and media types on files only. *)
let codec_v0_3_round_trip =
  let restrict (p : Part.t) =
    match p.content with
    | Text _ | Data _ -> { p with filename = None; media_type = None }
    | Raw _ | Url _ -> p
  in
  let message (m : Message.t) = { m with parts = List.map restrict m.parts } in
  let status (s : Task_status.t) = { s with message = Option.map message s.message } in
  let artifact (a : Artifact.t) = { a with parts = List.map restrict a.parts } in
  let restrict_event : Stream_response.t -> Stream_response.t = function
    | Task t ->
        Task { t with status = status t.status; history = List.map message t.history;
                      artifacts = List.map artifact t.artifacts }
    | Message m -> Message (message m)
    | Status_update e -> Status_update { e with status = status e.status }
    | Artifact_update e -> Artifact_update { e with artifact = artifact e.artifact }
  in
  test "0.3 codec round trip" (G.map restrict_event event)
    (through_text Codec_v0_3.stream_response_to_json Codec_v0_3.stream_response)

let sse_stream =
  let line =
    element
      [ "data: x"; "data:"; "data"; "data: \xc3\xa9"; "event: e"; "id: 1"; "retry: 5"; ": c"; "other: y"; ""; "" ]
  in
  let ended = G.map2 ( ^ ) line (element [ "\n"; "\r"; "\r\n" ]) in
  G.map2 (fun bom lines -> bom ^ String.concat "" lines) (element [ ""; "\xEF\xBB\xBF" ])
    (G.list_size (G.int_range 0 25) ended)

let sse_chunking =
  let gen = G.(pair sse_stream (list_size (0 -- 40) (1 -- 7))) in
  let events chunks =
    let p = Sse.create () in
    List.concat_map (fun c -> match Sse.feed p c with Ok evs -> evs | Error _ -> failwith "too large") chunks
  in
  let rec split s = function
    | n :: rest when String.length s > n ->
        String.sub s 0 n :: split (String.sub s n (String.length s - n)) rest
    | _ -> [ s ]
  in
  test ~count:1000 "SSE events do not depend on chunks" gen (fun (s, sizes) -> events (split s sizes) = events [ s ])

(* Updates of one task, as a stream delivers them. *)
let updates =
  let id = G.return (Task_id.of_string "t") in
  G.(list_size (0 -- 20) (oneof [ status_update id; artifact_update id ]))

let fold = List.fold_left Lifecycle.apply None

let no_duplicate_messages =
  test "history has no duplicate message ids" updates (fun evs ->
      match fold evs with
      | None -> evs = []
      | Some t ->
          let ids = List.filter_map (fun (m : Message.t) -> m.message_id) t.history in
          List.length ids = List.length (List.sort_uniq Message_id.compare ids))

let appended_in_order =
  test "appended artifact parts keep their order" updates (fun evs ->
      let expected id =
        List.fold_left
          (fun acc -> function
            | Stream_response.Artifact_update { artifact = a; append; _ } when a.artifact_id = id ->
                if append then acc @ a.parts else a.parts
            | _ -> acc)
          [] evs
      in
      match fold evs with
      | None -> evs = []
      | Some t -> List.for_all (fun (a : Artifact.t) -> a.parts = expected a.artifact_id) t.artifacts)

(* Whatever a stream does, its connection is released. *)
let released =
  let step =
    element
      [ `Task "WORKING"; `Task "COMPLETED"; `Task "INPUT_REQUIRED"; `Garbage; `Break; `Pause; `Hang ]
  in
  let gen = G.(triple (element [ 200; 200; 200; 503 ]) (list_size (0 -- 6) step) (0 -- 5)) in
  test "connections are always released" gen (fun (status, steps, cancel_after) ->
      Test_client.run @@ fun clock ->
      let transport, r =
        Mock.transport ~clock (fun req ->
            let chunk = function
              | `Task s ->
                  Mock.Chunk
                    (Mock.sse_data
                       (Mock.result_envelope ~id:(Mock.request_id req)
                          (`Assoc [ ("task", Test_client.task_json "t" s) ])))
              | `Garbage -> Mock.Chunk "data: {\n\n"
              | `Break -> Mock.Raise (Failure "reset")
              | `Pause -> Mock.Sleep 1.
              | `Hang -> Mock.Block
            in
            Mock.sse_reply ~status (List.map chunk steps))
      in
      let reconnect = Reconnect.make ~max_attempts:2 ~max_total_attempts:3 () in
      let client = create ~clock ~transport ~reconnect Test_client.endpoint in
      Eio.Fiber.first
        (fun () -> ignore (send_streaming_message client (Message.user_text "x")))
        (fun () -> Eio.Time.Mono.sleep clock (float_of_int cancel_after +. 0.5));
      r.opened = r.released && r.opened <= 4)

let tests =
  [ codec_round_trip; codec_v0_3_round_trip; sse_chunking; no_duplicate_messages; appended_in_order; released ]
