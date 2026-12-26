open Laccolith_tui
open Laccolith_host

type t = {
  base : Session_owner.t;
  active_worktree : Laccolith_verify.Worktree.lease option ref;
  switch_session : Session_owner.t -> string -> Tui_model.model -> string -> Tui_model.model;
  wait_for_approval : Tui_model.model -> Tui_model.model * Tui_model.approval_decision;
}

let enter {base;active_worktree;switch_session;_} (m:Tui_model.model) =
  match !active_worktree with
  | Some lease ->
      let changed =
        match Laccolith_verify.Worktree.status lease with
        | Ok xs -> Printf.sprintf "%d changed" (List.length xs)
        | Error _ -> "status unavailable"
      in
      {
        m with
        pending_action = None;
        status_flash =
          Some
            (Printf.sprintf
               "Already in isolated worktree (%s · %s · /publish or /discard)"
               lease.path changed);
      }
  | None -> (
      let target = Filename.concat (Filename.get_temp_dir_name ())
          (Workspace_state.fresh_session "laccolith-wt") in
      match
        Laccolith_verify.Worktree.create
          ~repo_root:base.ctx.workspace_root ~target_dir:target
      with
      | Error msg ->
          {
            m with
            pending_action = None;
            status_flash = Some ("Worktree failed: " ^ msg);
          }
      | Ok lease -> (
          match Session_owner.open_session ~workspace_root:lease.path
                  ~session_id:(Workspace_state.fresh_session "isolated") with
          | exception Workspace_state.Unsafe_state error ->
              let cleanup = match Laccolith_verify.Worktree.remove lease with
                | Ok () -> ""
                | Error msg -> "; retained " ^ lease.path ^ ": " ^ msg in
              {m with pending_action=None;
                status_flash=Some ("Worktree open failed: " ^ error ^ cleanup)}
          | isolated ->
              active_worktree := Some lease;
              Laccolith_store.append_event base.ctx.store ~session_id:base.ctx.session_id
                ~kind:"worktree_entered" ~payload:lease.path;
              switch_session isolated "isolated-worktree" m
                ("Entered isolated worktree: " ^ lease.path
                 ^ " (separate session; grant trust there to enable tools)")))

let publish {base;active_worktree;switch_session;wait_for_approval} (m:Tui_model.model) =
  match !active_worktree with
  | None ->
      {
        m with
        pending_action = None;
        status_flash =
          Some "Not in an isolated worktree (run /worktree first)";
      }
  | Some lease -> (
      match Laccolith_verify.Worktree.diff lease with
      | Error msg ->
          {
            m with
            pending_action = None;
            status_flash = Some ("Diff failed: " ^ msg);
          }
      | Ok diff_txt when String.trim diff_txt = "" ->
          {
            m with
            pending_action = None;
            status_flash =
              Some
                "Worktree has no changes to publish (use /discard to exit)";
          }
      | Ok diff_txt ->
          let preview =
            String.split_on_char '\n' diff_txt
          in
          let m_prompt =
            {
              m with
              pending_action = None;
              approval =
                Some
                  {
                    call_id = "worktree-publish";
                    title =
                      "publish worktree → " ^ base.ctx.workspace_root;
                    preview_lines = preview;
                    always_scope = None;
                    denying_with_feedback = false;
                    feedback_buf = "";
                  };
              approval_decision = None;
            }
          in
          let m_dec, dec = wait_for_approval m_prompt in
          (match dec with
          | Decision_allow -> (
              match Publication.publish base.ctx lease ~approved_patch:diff_txt with
              | Error msg ->
                  {
                    m_dec with
                    status_flash = Some ("Publish blocked: " ^ msg);
                  }
              | Ok pr ->
                  (* Publication grants no permission to delete concurrent,
                     committed or ignored files in the isolated tree. *)
                  active_worktree := None;
                  base.ctx.generation <- base.ctx.generation + 1;
                  Laccolith_store.append_event base.ctx.store ~session_id:base.ctx.session_id
                    ~kind:"worktree_published" ~payload:pr.diff_stat;
                  switch_session base "direct-guarded" m_dec
                    (Printf.sprintf "Published %d file(s). Retained worktree %s"
                       pr.files_changed lease.path))
          | Decision_always | Decision_cancel | Decision_deny _ ->
              {
                m_dec with
                status_flash =
                  Some
                    "Publish cancelled; changes remain isolated in worktree";
              }))

let discard {base;active_worktree;switch_session;wait_for_approval} (m:Tui_model.model) =
  match !active_worktree with
  | None ->
      {
        m with
        pending_action = None;
        status_flash = Some "No active isolated worktree";
      }
  | Some lease ->
      let blocked msg = {m with pending_action=None;
        status_flash=Some ("Discard blocked; retained " ^ lease.path ^ ": " ^ msg)} in
      match Laccolith_verify.Worktree.diff lease with
      | Error msg -> blocked msg
      | Ok approved_patch ->
          let prompt : Tui_model.approval_prompt = {
            call_id="worktree-discard"; title="Discard checkout and changes in " ^ lease.path;
            preview_lines=String.split_on_char '\n' approved_patch; always_scope=None;
            denying_with_feedback=false; feedback_buf="" } in
          let reviewed, decision = wait_for_approval {m with pending_action=None;
            approval=Some prompt; approval_decision=None} in
          match decision with
          | Decision_always | Decision_cancel | Decision_deny _ ->
              {reviewed with status_flash=Some "Discard cancelled; retained worktree"}
          | Decision_allow ->
              match Laccolith_verify.Worktree.discard lease ~approved_patch with
              | Error msg -> blocked msg
              | Ok () ->
                  active_worktree := None;
                  Laccolith_store.append_event base.ctx.store ~session_id:base.ctx.session_id
                    ~kind:"worktree_discarded" ~payload:lease.path;
                  switch_session base "direct-guarded" reviewed "Discarded isolated worktree"
