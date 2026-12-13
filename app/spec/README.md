# App specification container

[Journal execution flow](journal_execution_flow.mli) walks through the App,
Worker and Sync paths. Run `dune build @doc` and open
`_build/default/_doc/_html/logseq_journal/index.html`.

Do not use recursive `include_subdirs` to merge future specifications into one
library. Add another area only when it has actual contracts and consumers.

- [Timeline paging contract](timeline_cursor/timeline_cursor.mli)
- [App/Worker interaction boundary](worker_coordination/README.md)
