let () =
  Logseq_db_worker_lui.Journal_cognito_session.register_native_entry ();
  Journal_background_bridge.register ();
  Journal_bridge.register Application.native_hooks
