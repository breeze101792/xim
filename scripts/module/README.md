# Module design guide

How to add a module and its tests in this repo.

## Adding a module

1. Create `scripts/module/<Name>.vim`.
   - Keep the module self-contained: do not depend on other module files.
     Read optional globals with `get(g:, ...)`.
   - Name public functions `<Module>_<Thing>()`; keep helpers script-local `s:`.
   - Register commands/functions idempotently (`command!`) so `:Reload`
     (re-sourcing `Module.vim`) does not fail.
   - If state must survive `:Reload`, store it in a global (`g:<module>_state`)
     initialized with `get(g:, ...)`, not in `s:` variables.
   - Keep Vim 9.x and Neovim 0.12 compatible using built-in features only.
   - If the file uses backslash line continuations, drop `C` from `cpoptions`
     at the top and restore it at the bottom (see `LLMAgent.vim`).

2. Document the module at the beginning of the module file.
   Put a header comment block at the top covering:
   - purpose and behaviour
   - settings and globals
   - commands and key mappings
   - public functions / definition API with examples
   - output/format behaviour
   - dependencies and supported editors

   Keep it in sync with the code. Do not add a separate doc file for a module.

3. Enable the module through a flag.
   - In `scripts/module/Module.vim`, add a gated source using the existing
     pattern (default `'n'`):

     ```vim
     if get(g:, 'IDE_MDOULE_<NAME>', 'n') == 'y'
         exe "source " . g:IDE_ENV_ROOT_PATH . "/scripts/module/<Name>.vim"
     endif
     ```

   - Set `g:IDE_MDOULE_<NAME> = 'y'` in `scripts/adaptation/AdpModule.vim`
     and/or `scripts/adaptation/AdpPlugin.vim` depending on where the module
     should be enabled (check the existing flag blocks there).

4. Integrate with existing loaders only when needed.
   - Project config (`proj.vim`) is sourced by
     `scripts/framework/EnviromentFramework.vim` and
     `scripts/module/ProjectManager.vim`.
   - If a global hook must be called from an existing file, guard it:
     `if exists('*Module_Hook')` so the module can still be disabled.

Reference implementation: `scripts/module/TaskManager.vim`.

## Adding tests

Test location and conventions are documented in
`scripts/module/test/README.md`. Summary:

1. Create `scripts/module/test/<Name>_test.vim` (one module, one script).
   - Self-contained harness, Vim/Neovim built-ins only, no test framework.
   - Copy the harness block (`s:Assert`, `s:AssertEq`, `s:all_tests` loop,
     `_test_summary.txt` writer) from
     `scripts/module/test/LLMAgent_test.vim` or
     `scripts/module/test/TaskManager_test.vim`.
   - Name tests `s:Test_<name>` and register them in `s:all_tests`; invoke with
     `function('s:Test_' . s:t)` (do not hard-code `<SNR>1`).
   - Locate the module from `getcwd() . '/scripts/module/<Name>.vim'` and error
     clearly if run outside the project root.
   - Set temp `g:IDE_ENV_*` paths and clean up temp dirs and scratch buffers;
     reset shared state before each test.
   - Test pure helpers and state transitions; live jobs/UI paths that need a
     real event loop stay manual.
   - Write the summary to `_test_summary.txt` and exit non-zero on failure
     (`cquit!`).
   - Use `let s:save_cpo = &cpoptions` / `set cpoptions-=C` when using
     continuations (needed under `vim -u NONE`).

2. Run from the project root:

   ```sh
   vim -e -s -u NONE -S scripts/module/test/<Name>_test.vim
   nvim --headless -u NONE --cmd 'set noswapfile' -S scripts/module/test/<Name>_test.vim
   ```

Reference test: `scripts/module/test/TaskManager_test.vim`.
