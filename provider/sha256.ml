(* Small, pure SHA-256 and HMAC-SHA256 implementation for provider signing.
   Provider credentials never enter this module's diagnostics or exceptions. *)
let k = [|
  0x428a2f98l; 0x71374491l; 0xb5c0fbcfl; 0xe9b5dba5l; 0x3956c25bl; 0x59f111f1l; 0x923f82a4l; 0xab1c5ed5l;
  0xd807aa98l; 0x12835b01l; 0x243185bel; 0x550c7dc3l; 0x72be5d74l; 0x80deb1fel; 0x9bdc06a7l; 0xc19bf174l;
  0xe49b69c1l; 0xefbe4786l; 0x0fc19dc6l; 0x240ca1ccl; 0x2de92c6fl; 0x4a7484aal; 0x5cb0a9dcl; 0x76f988dal;
  0x983e5152l; 0xa831c66dl; 0xb00327c8l; 0xbf597fc7l; 0xc6e00bf3l; 0xd5a79147l; 0x06ca6351l; 0x14292967l;
  0x27b70a85l; 0x2e1b2138l; 0x4d2c6dfcl; 0x53380d13l; 0x650a7354l; 0x766a0abbl; 0x81c2c92el; 0x92722c85l;
  0xa2bfe8a1l; 0xa81a664bl; 0xc24b8b70l; 0xc76c51a3l; 0xd192e819l; 0xd6990624l; 0xf40e3585l; 0x106aa070l;
  0x19a4c116l; 0x1e376c08l; 0x2748774cl; 0x34b0bcb5l; 0x391c0cb3l; 0x4ed8aa4al; 0x5b9cca4fl; 0x682e6ff3l;
  0x748f82eel; 0x78a5636fl; 0x84c87814l; 0x8cc70208l; 0x90befffal; 0xa4506cebl; 0xbef9a3f7l; 0xc67178f2l;
|]

let rotr x n = Int32.logor (Int32.shift_right_logical x n) (Int32.shift_left x (32-n))
let ch x y z = Int32.logxor (Int32.logand x y) (Int32.logand (Int32.lognot x) z)
let maj x y z = Int32.logxor (Int32.logxor (Int32.logand x y) (Int32.logand x z)) (Int32.logand y z)
let bs0 x = Int32.logxor (Int32.logxor (rotr x 2) (rotr x 13)) (rotr x 22)
let bs1 x = Int32.logxor (Int32.logxor (rotr x 6) (rotr x 11)) (rotr x 25)
let ss0 x = Int32.logxor (Int32.logxor (rotr x 7) (rotr x 18)) (Int32.shift_right_logical x 3)
let ss1 x = Int32.logxor (Int32.logxor (rotr x 17) (rotr x 19)) (Int32.shift_right_logical x 10)

let digest_bytes input =
  let len = String.length input in
  let padded = ((len + 9 + 63) / 64) * 64 in
  let b = Bytes.make padded '\000' in
  Bytes.blit_string input 0 b 0 len;
  Bytes.set b len '\x80';
  let bits = Int64.mul (Int64.of_int len) 8L in
  for i = 0 to 7 do
    Bytes.set b (padded - 1 - i) (Char.chr (Int64.to_int (Int64.logand 0xffL (Int64.shift_right_logical bits (8*i)))))
  done;
  let h = [|0x6a09e667l; 0xbb67ae85l; 0x3c6ef372l; 0xa54ff53al;
            0x510e527fl; 0x9b05688cl; 0x1f83d9abl; 0x5be0cd19l|] in
  for base = 0 to padded / 64 - 1 do
    let w = Array.make 64 0l in
    for i = 0 to 15 do
      let p = base * 64 + i * 4 in
      let byte n = Int32.of_int (Char.code (Bytes.get b (p+n))) in
      w.(i) <- Int32.logor (Int32.shift_left (byte 0) 24)
        (Int32.logor (Int32.shift_left (byte 1) 16)
           (Int32.logor (Int32.shift_left (byte 2) 8) (byte 3)))
    done;
    for i = 16 to 63 do
      w.(i) <- Int32.add (Int32.add (ss1 w.(i-2)) w.(i-7))
        (Int32.add (ss0 w.(i-15)) w.(i-16))
    done;
    let a = ref h.(0) and bb = ref h.(1) and c = ref h.(2) and d = ref h.(3)
    and e = ref h.(4) and f = ref h.(5) and g = ref h.(6) and hh = ref h.(7) in
    for i = 0 to 63 do
      let t1 = Int32.add
          (Int32.add (Int32.add !hh (bs1 !e)) (ch !e !f !g))
          (Int32.add k.(i) w.(i)) in
      let t2 = Int32.add (bs0 !a) (maj !a !bb !c) in
      hh := !g; g := !f; f := !e; e := Int32.add !d t1;
      d := !c; c := !bb; bb := !a; a := Int32.add t1 t2
    done;
    h.(0) <- Int32.add h.(0) !a; h.(1) <- Int32.add h.(1) !bb;
    h.(2) <- Int32.add h.(2) !c; h.(3) <- Int32.add h.(3) !d;
    h.(4) <- Int32.add h.(4) !e; h.(5) <- Int32.add h.(5) !f;
    h.(6) <- Int32.add h.(6) !g; h.(7) <- Int32.add h.(7) !hh
  done;
  let out = Bytes.create 32 in
  Array.iteri (fun i x ->
    for j = 0 to 3 do Bytes.set out (i*4+j) (Char.chr (Int32.to_int (Int32.logand 0xffl (Int32.shift_right_logical x (24-8*j))))) done) h;
  Bytes.to_string out

let hex s =
  let b = Buffer.create (String.length s * 2) in
  String.iter (fun c -> Buffer.add_string b (Printf.sprintf "%02x" (Char.code c))) s;
  Buffer.contents b

let digest_hex s = hex (digest_bytes s)
let hmac key message =
  let key = if String.length key > 64 then digest_bytes key else key in
  let pad which = String.init 64 (fun i -> Char.chr ((if i < String.length key then Char.code key.[i] else 0) lxor which)) in
  digest_bytes (pad 0x5c ^ digest_bytes (pad 0x36 ^ message))
let hmac_hex key message = hex (hmac key message)
let hmac_raw key message = hmac key message
