(** Envelopes encrypt raw file bytes using caller-supplied crypto. The codec
    performs no file I/O. *)

type crypto =
  { encrypt : key:string -> plaintext:string -> (string * string, string) result
  ; decrypt : key:string -> iv:string -> ciphertext:string -> (string, string) result
  }

val encode
  :  maximum_plaintext_bytes:int
  -> crypto:crypto
  -> key:string option
  -> string
  -> (string, string) result

type decode_error =
  | Invalid_limit
  | Wire_too_large
  | Plaintext_too_large
  | Malformed_envelope
  | Malformed_transit of string
  | Decryption_failed of string
  | Checksum_mismatch

(** Only a successful [decode] creates this value, binding plaintext to the
    expected version. *)
type verified
val verified_bytes : verified -> string
val verified_version : verified -> Logseq_db_types.Asset_descriptor.version

(** With a key, an envelope candidate that fails parsing or decryption is
    rejected even if its raw wire checksum matches. *)
val decode
  :  maximum_plaintext_bytes:int
  -> crypto:crypto
  -> key:string option
  -> expected:Logseq_db_types.Asset_descriptor.version
  -> string
  -> (verified, decode_error) result

val checksum : string -> string
val decode_error_message : decode_error -> string
