type env =
  { application_support_directory : string
  ; asset_upload_database_path : string
  }
;;

let migration_name = "asset-upload-intents-journal-format-v1"

let registry : env Named_migrations.migration list =
  [ { Named_migrations.name = migration_name
    ; run =
        (fun env ->
           Asset_upload_store.migrate_legacy_format_v1
             ~database_path:env.asset_upload_database_path)
    }
  ]
;;

let asset_upload_database_path ~application_support_directory =
  Filename.concat application_support_directory "asset-upload-intents.sqlite"
;;

let migration_database_path ~application_support_directory =
  Filename.concat application_support_directory "migration.sqlite"
;;

let migration_error = function
  | Named_migrations.Invalid_name name -> "Invalid migration name: " ^ name
  | Duplicate_name name -> "Duplicate migration name: " ^ name
  | Storage_error message -> "Migration ledger failed: " ^ message
  | Migration_failed { name; message } ->
    "Migration failed (" ^ name ^ "): " ^ message
;;

let prepare_ledger_path path =
  try
    let fd = Unix.openfile path [ Unix.O_RDWR; Unix.O_CREAT ] 0o600 in
    Unix.close fd;
    Unix.chmod path 0o600;
    Ok ()
  with exn -> Error (Printexc.to_string exn)
;;

let run_steps ~application_support_directory steps =
  let ledger = migration_database_path ~application_support_directory in
  if application_support_directory = ""
     || String.contains application_support_directory '\000'
  then Error (migration_error (Named_migrations.Storage_error "Invalid application support directory"))
  else
    match prepare_ledger_path ledger with
    | Error message ->
      Error (migration_error (Named_migrations.Storage_error message))
    | Ok () ->
      let env =
        { application_support_directory
        ; asset_upload_database_path =
            asset_upload_database_path ~application_support_directory
        }
      in
      Named_migrations.run ~path:ledger ~env steps
      |> Result.map_error migration_error
;;

let run ~application_support_directory =
  run_steps ~application_support_directory registry
;;
