type credentials = { access_key : string; secret_key : string; session_token : string option }

let authority_and_path url =
  let start = if String.starts_with ~prefix:"https://" url then 8 else if String.starts_with ~prefix:"http://" url then 7 else 0 in
  let rest = String.sub url start (String.length url - start) in
  match String.index_opt rest '/' with
  | None -> rest, "/"
  | Some i -> String.sub rest 0 i, String.sub rest i (String.length rest - i)

let region_of_host host =
  match String.split_on_char '.' host with
  | _service :: region :: "amazonaws" :: _ -> region
  | _ -> "us-east-1"

let date () =
  match Sys.getenv_opt "LACCOLITH_AWS_DATE" with
  | Some value when String.length value = 16 -> value
  | _ ->
      let tm = Unix.gmtime (Unix.time ()) in
      Printf.sprintf "%04d%02d%02dT%02d%02d%02dZ" (tm.Unix.tm_year + 1900)
        (tm.Unix.tm_mon + 1) tm.Unix.tm_mday tm.Unix.tm_hour tm.Unix.tm_min tm.Unix.tm_sec

(* Bedrock model IDs are one URI label, including ARN slashes and version
   colons. SigV4 canonicalizes the already escaped path for non-S3 requests. *)
let encode_label text =
  let b = Buffer.create (String.length text) in
  String.iter (function
    | ('a'..'z' | 'A'..'Z' | '0'..'9' | '-' | '_' | '.' | '~') as c -> Buffer.add_char b c
    | c -> Printf.bprintf b "%%%02X" (Char.code c)) text;
  Buffer.contents b

let sign ~url ~body ~credentials =
  let host, path = authority_and_path url in
  let region = region_of_host host and service = "bedrock" in
  let timestamp = date () in
  let day = String.sub timestamp 0 8 in
  let payload = Sha256.digest_hex body in
  let token = match credentials.session_token with
    | Some value when String.trim value <> "" -> ["x-amz-security-token", String.trim value]
    | _ -> [] in
  let headers = ["host",host; "x-amz-content-sha256",payload; "x-amz-date",timestamp] @ token in
  let canonical_headers = String.concat "" (List.map (fun (k, v) -> k ^ ":" ^ v ^ "\n") headers) in
  let signed_headers = String.concat ";" (List.map fst headers) in
  let path = String.split_on_char '/' path |> List.map encode_label |> String.concat "/" in
  let canonical = String.concat "\n" ["POST"; path; ""; canonical_headers; signed_headers; payload] in
  let scope = String.concat "/" [day; region; service; "aws4_request"] in
  let string_to_sign = String.concat "\n" ["AWS4-HMAC-SHA256"; timestamp; scope; Sha256.digest_hex canonical] in
  let k_date = Sha256.hmac_raw ("AWS4" ^ credentials.secret_key) day in
  let k_region = Sha256.hmac_raw k_date region in
  let k_service = Sha256.hmac_raw k_region service in
  let key = Sha256.hmac_raw k_service "aws4_request" in
  let signature = Sha256.hex (Sha256.hmac_raw key string_to_sign) in
  let auth = Printf.sprintf "AWS4-HMAC-SHA256 Credential=%s/%s, SignedHeaders=%s, Signature=%s"
      credentials.access_key scope signed_headers signature in
  ("Authorization: " ^ auth) :: List.map (fun (k,v) -> k ^ ": " ^ v) headers
