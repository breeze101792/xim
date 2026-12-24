" File: TaskManager_test.vim
" Description: Self-contained unit tests for TaskManager.vim.
"   Run with:  vim -e -s -u NONE -S scripts/module/test/TaskManager_test.vim
"   Neovim:    nvim --headless -u NONE --cmd 'set noswapfile' -S scripts/module/test/TaskManager_test.vim
"
" Tests cover the pure-logic helpers that run without external services or
" live processes: validation, resolution/merge, list/picker rows, argv/cwd/
" project-root helpers, completion, quickfix parsing cwd resolution, refused
" runs, project bucket lifecycle, and reload persistence.
" Live job paths (quickfix run, terminal split, stop/force stop) are checked
" manually.

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Test harness
""""""""""""""""""""""""""""""""""""""""""""""""""""""

let s:save_cpo = &cpoptions
set cpoptions-=C

let s:tests_run = 0
let s:tests_failed = 0
let s:tests_passed = 0
let s:failure_log = []

function! s:Assert(cond, msg)
    let s:tests_run += 1
    if a:cond
        let s:tests_passed += 1
    else
        let s:tests_failed += 1
        silent! echo 'FAIL: ' . a:msg
        call add(s:failure_log, a:msg)
    endif
endfunction

function! s:AssertEq(actual, expected, msg)
    if type(a:actual) == type(a:expected) && a:actual ==# a:expected
        call s:Assert(1, a:msg)
    else
        call s:Assert(0, a:msg . ' — got ' . string(a:actual) . ', expected ' . string(a:expected))
    endif
endfunction

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Setup
""""""""""""""""""""""""""""""""""""""""""""""""""""""

let s:module_path = getcwd() . '/scripts/module/TaskManager.vim'
if !filereadable(s:module_path)
    call writefile(['ERROR: cannot find ' . s:module_path, 'Run this test from the project root: vim -e -s -u NONE -S scripts/module/test/TaskManager_test.vim'], '_test_summary.txt')
    cquit!
endif

let s:orig_cwd = getcwd()
let s:orig_config_path = get(g:, 'IDE_ENV_CONFIG_PATH', '')
let s:orig_proj_data = get(g:, 'IDE_ENV_PROJ_DATA_PATH', '')

let s:base_tmp = tempname()
call mkdir(s:base_tmp . '/config', 'p')
call mkdir(s:base_tmp . '/project/.vimproject', 'p')
let s:config_dir = s:base_tmp . '/config'
let s:proj_data_dir = s:base_tmp . '/project/.vimproject'
let s:project_root = s:base_tmp . '/project'

let g:IDE_ENV_CONFIG_PATH = s:config_dir
let g:IDE_ENV_PROJ_DATA_PATH = s:proj_data_dir

execute 'source' fnameescape(s:module_path)

function! s:Norm(path) abort
    let l:p = fnamemodify(a:path, ':p')
    if len(l:p) > 1
        let l:p = substitute(l:p, '/\+$', '', '')
    endif
    return l:p
endfunction

function! s:NewTempDir(name) abort
    let l:dir = s:base_tmp . '/' . a:name
    if !isdirectory(l:dir)
        call mkdir(l:dir, 'p')
    endif
    return l:dir
endfunction

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Tests
""""""""""""""""""""""""""""""""""""""""""""""""""""""

function! s:Test_ScopeValidation() abort
    call s:AssertEq(TaskDefine('bogus', 'x', {'cmd': 'true'}), 0, 'invalid scope rejected')
    call s:AssertEq(TaskManager_Resolve('x'), {}, 'invalid scope adds nothing')
    call s:AssertEq(TaskDefine('default', 'x', {'cmd': 'c0'}), 1, 'default scope accepted')
    call s:AssertEq(TaskManager_Resolve('x').scope, 'default', 'default scope visible')
    call s:AssertEq(TaskDefine('user', 'x', {'cmd': 'c1'}), 1, 'user scope accepted')
    call s:AssertEq(TaskManager_Resolve('x').scope, 'user', 'user scope wins')
    call s:AssertEq(TaskDefine('project', 'x', {'cmd': 'c2'}), 1, 'project scope accepted')
    call s:AssertEq(TaskManager_Resolve('x').scope, 'project', 'project scope wins')
endfunction

function! s:Test_NameValidation() abort
    call s:AssertEq(TaskDefine('user', '', {'cmd': 'true'}), 0, 'empty name rejected')
    call s:AssertEq(TaskDefine('user', 'a b', {'cmd': 'true'}), 0, 'space name rejected')
    call s:AssertEq(TaskDefine('user', 'a/b', {'cmd': 'true'}), 0, 'slash name rejected')
    call s:AssertEq(TaskDefine('user', 'a|b', {'cmd': 'true'}), 0, 'pipe name rejected')
    call s:AssertEq(TaskDefine('user', 42, {'cmd': 'true'}), 0, 'non-string name rejected')
    call s:AssertEq(TaskDefine('user', 'a-b_c.1', {'cmd': 'true'}), 1, 'valid name accepted')
    call s:Assert(!empty(TaskManager_Resolve('a-b_c.1')), 'valid name resolves')
endfunction

function! s:Test_SpecValidation() abort
    let l:before = TaskManager_ListRows()
    let l:bad_specs = [
        \ 'not a dict',
        \ {'bogus': 'x'},
        \ {'cmd': ''},
        \ {'cmd': []},
        \ {'cmd': ['sh', '']},
        \ {'cmd': ['sh', 1]},
        \ {'cmd': 5},
        \ {'cwd': ''},
        \ {'cwd': []},
        \ {'mode': 'bogus'},
        \ {'errorformat': ''},
        \ {'errorformat': 0},
        \ {'env': []},
        \ {'env': {'A': 1}},
        \ {'env': {'': 'x'}},
        \ ]
    for l:spec in l:bad_specs
        call s:AssertEq(TaskDefine('user', 'bad', l:spec), 0, 'bad spec rejected: ' . string(l:spec))
    endfor
    call s:AssertEq(TaskManager_Resolve('bad'), {}, 'bad specs added nothing')
    call s:AssertEq(TaskManager_ListRows(), l:before, 'registry unchanged after bad specs')
endfunction

function! s:Test_SameScopeReplace() abort
    call s:AssertEq(TaskDefine('user', 'x', {'cmd': 'one', 'errorformat': '%f:%l: %m'}), 1, 'first define')
    call s:AssertEq(TaskDefine('user', 'x', {'cmd': 'two'}), 1, 'redefine same scope')
    let l:r = TaskManager_Resolve('x')
    call s:AssertEq(l:r.spec.cmd, 'two', 'new cmd kept')
    call s:Assert(!has_key(l:r.spec, 'errorformat'), 'old errorformat dropped')
    let l:count = 0
    for l:t in TaskManager_List()
        if l:t.name ==# 'x'
            let l:count += 1
        endif
    endfor
    call s:AssertEq(l:count, 1, 'no duplicate entry')
endfunction

function! s:Test_DefaultsAndReset() abort
    let l:r = TaskManager_Resolve('build')
    call s:AssertEq(l:r.scope, 'default', 'build default scope')
    call s:AssertEq(l:r.spec.cmd, 'make', 'build cmd make')
    call s:AssertEq(TaskManager_Resolve('clean').spec.cmd, 'make clean', 'clean cmd make clean')
    call s:AssertEq(TaskDefine('user', 'temp', {'cmd': 'true'}), 1, 'define temp')
    call TaskManager_Reset()
    call s:AssertEq(TaskManager_Resolve('temp'), {}, 'reset clears user task')
    call s:AssertEq(TaskManager_Resolve('build').spec.cmd, 'make', 'reset restores build')
    execute 'source' fnameescape(s:module_path)
    call s:AssertEq(TaskManager_Resolve('build').scope, 'default', 'reload restores build')
    call s:AssertEq(TaskManager_Resolve('clean').scope, 'default', 'reload restores clean')
endfunction

function! s:Test_MergeScalarFields() abort
    call s:AssertEq(TaskDefine('default', 'x', {'cmd': 'c0', 'cwd': 'd0', 'mode': 'terminal', 'errorformat': 'e0'}), 1, 'default x')
    call s:AssertEq(TaskDefine('user', 'x', {'cwd': 'd1'}), 1, 'user x')
    call s:AssertEq(TaskDefine('project', 'x', {'mode': 'quickfix'}), 1, 'project x')
    let l:r = TaskManager_Resolve('x')
    call s:AssertEq(l:r.scope, 'project', 'effective scope project')
    call s:AssertEq(l:r.spec.cmd, 'c0', 'cmd inherited from default')
    call s:AssertEq(l:r.spec.cwd, 'd1', 'cwd overridden by user')
    call s:AssertEq(l:r.spec.mode, 'quickfix', 'mode overridden by project')
    call s:AssertEq(l:r.spec.errorformat, 'e0', 'errorformat inherited from default')
    call s:AssertEq(l:r.overridden, ['default', 'user'], 'overridden lower scopes')
endfunction

function! s:Test_MergeEnvPerKey() abort
    call s:AssertEq(TaskDefine('default', 'x', {'cmd': 'true', 'env': {'A': '1', 'B': '2'}}), 1, 'default env')
    call s:AssertEq(TaskDefine('user', 'x', {'env': {'B': '9', 'C': '3'}}), 1, 'user env')
    let l:r = TaskManager_Resolve('x')
    call s:AssertEq(l:r.spec.env, {'A': '1', 'B': '9', 'C': '3'}, 'env merged per key')
endfunction

function! s:Test_ResolveScopeAndShadow() abort
    call s:AssertEq(TaskDefine('default', 'x', {'cmd': 'c0'}), 1, 'default x')
    call s:AssertEq(TaskDefine('user', 'x', {'cmd': 'c1'}), 1, 'user x')
    call s:AssertEq(TaskDefine('project', 'x', {'cmd': 'c2'}), 1, 'project x')
    let l:r = TaskManager_Resolve('x')
    call s:AssertEq(l:r.scope, 'project', 'scope project')
    call s:AssertEq(l:r.overridden, ['default', 'user'], 'shadow list')
    call s:AssertEq(TaskManager_Resolve('nope'), {}, 'unknown resolves empty')
endfunction

function! s:Test_ListRowsSorted() abort
    call s:AssertEq(TaskDefine('user', 'zeta', {'cmd': 'z'}), 1, 'define zeta')
    call s:AssertEq(TaskDefine('user', 'alpha', {'cmd': 'a'}), 1, 'define alpha')
    call s:AssertEq(TaskDefine('user', 'build', {'cmd': 'make-user'}), 1, 'define build user')
    call s:AssertEq(TaskDefine('project', 'nocmd', {'cwd': '/tmp'}), 1, 'define project nocmd')
    let l:rows = TaskManager_ListRows()
    call s:AssertEq(l:rows[0], "# name\t" . 'scope' . "\t" . 'cmd' . "\t" . 'overridden', 'header row')
    call s:AssertEq(len(l:rows), 6, 'header + alpha, build, clean, nocmd, zeta')
    call s:AssertEq(l:rows[1], "alpha\tuser\ta\t-", 'alpha row')
    call s:AssertEq(l:rows[2], "build\tuser\tmake-user\tdefault", 'build override row')
    call s:AssertEq(l:rows[4], "nocmd\tproject\t<missing cmd>\t-", 'missing cmd row')
endfunction

function! s:Test_BuildArgv() abort
    let l:src = ['a', 'b']
    let l:out = TaskManager_BuildArgv(l:src)
    call s:AssertEq(l:out, ['a', 'b'], 'list passthrough')
    call add(l:out, 'c')
    call s:AssertEq(l:src, ['a', 'b'], 'list copy not aliased')
    let l:cmd = 'echo a | cat'
    let l:argv = TaskManager_BuildArgv(l:cmd)
    call s:AssertEq(l:argv[0], &shell, 'shell element first')
    call s:AssertEq(l:argv[-1], l:cmd, 'command element last')
    call s:AssertEq(l:argv[1 : len(l:argv) - 2], split(&shellcmdflag), 'shell flag elements in middle')
endfunction

function! s:Test_ProjectRootResolution() abort
    let l:dirA = s:NewTempDir('rootA')
    let l:proj = l:dirA . '/.vimproject'
    call mkdir(l:proj, 'p')
    call mkdir(l:dirA . '/sub/deep', 'p')
    call mkdir(l:dirA . '/.git', 'p')

    let g:IDE_ENV_PROJ_DATA_PATH = l:dirA
    call s:AssertEq(s:Norm(TaskManager_ProjectRoot()), s:Norm(l:dirA), 'env dir used directly')

    let g:IDE_ENV_PROJ_DATA_PATH = l:proj
    call s:AssertEq(s:Norm(TaskManager_ProjectRoot()), s:Norm(l:dirA), '.vimproject parent')

    execute 'cd ' . fnameescape(l:dirA . '/sub/deep')
    let g:IDE_ENV_PROJ_DATA_PATH = ''
    call s:AssertEq(s:Norm(TaskManager_ProjectRoot()), s:Norm(l:dirA), 'marker search from subdir')

    let l:dirB = s:NewTempDir('rootB')
    execute 'cd ' . fnameescape(l:dirB)
    call s:AssertEq(s:Norm(TaskManager_ProjectRoot()), s:Norm(l:dirB), 'fallback getcwd')
    execute 'cd ' . fnameescape(s:orig_cwd)
    let g:IDE_ENV_PROJ_DATA_PATH = s:proj_data_dir
endfunction

function! s:Test_ResolveCwd() abort
    call s:AssertEq(TaskManager_ResolveCwd({}), s:Norm(s:project_root), 'empty cwd -> project root')
    call s:AssertEq(TaskManager_ResolveCwd({'cwd': 'sub'}), s:Norm(s:project_root . '/sub'), 'relative cwd -> root/sub')
    call s:AssertEq(TaskManager_ResolveCwd({'cwd': '/tmp'}), s:Norm('/tmp'), 'absolute cwd kept')
endfunction

function! s:Test_Completion() abort
    call s:AssertEq(TaskDefine('user', 'burn', {'cmd': 'true'}), 1, 'burn')
    call s:AssertEq(TaskDefine('user', 'flash', {'cmd': 'true'}), 1, 'flash')
    call s:AssertEq(TaskManager_Complete('bu', '', 0), ['build', 'burn'], 'prefix bu')
    call s:AssertEq(TaskManager_Complete('', '', 0), ['build', 'burn', 'clean', 'flash'], 'empty prefix all sorted')
    call s:AssertEq(TaskManager_Complete('zzz', '', 0), [], 'no match')
endfunction

function! s:Test_PickerLines() abort
    call s:AssertEq(TaskDefine('project', 'build', {'cmd': 'proj-make'}), 1, 'project build')
    call s:AssertEq(TaskDefine('user', 'flash', {'cmd': 'f'}), 1, 'user flash')
    let l:lines = TaskManager_PickerLines()
    call s:AssertEq(l:lines, ['1. build [project]', '2. clean [default]', '3. flash [user]'], 'picker lines')
endfunction

function! s:Test_ReloadPersistence() abort
    call s:AssertEq(TaskDefine('user', 'u', {'cmd': 'true'}), 1, 'define user u')
    call s:AssertEq(TaskDefine('project', 'p', {'cmd': 'true'}), 1, 'define project p')
    let g:taskmanager_state.last = {'name': 'sentinel', 'mode': 'quickfix', 'qfid': 7}
    execute 'source' fnameescape(s:module_path)
    call s:Assert(!empty(TaskManager_Resolve('u')), 'user task survives reload')
    call s:Assert(!empty(TaskManager_Resolve('p')), 'project task survives reload')
    call s:AssertEq(TaskManager_Resolve('build').scope, 'default', 'default restored after reload')
    call s:AssertEq(g:taskmanager_state.last.name, 'sentinel', 'last output state survives reload')
    call s:AssertEq(exists(':TaskRun'), 2, 'TaskRun command defined')
    call s:AssertEq(exists(':TaskList'), 2, 'TaskList command defined')
    call s:AssertEq(exists(':TaskStop'), 2, 'TaskStop command defined')
    call s:AssertEq(exists(':TaskOutput'), 2, 'TaskOutput command defined')
    let l:count = 0
    for l:t in TaskManager_List()
        if l:t.name ==# 'u'
            let l:count += 1
        endif
    endfor
    call s:AssertEq(l:count, 1, 'no duplicate after reload')
endfunction

function! s:Test_ParseOutputResolvesCwd() abort
    let l:cwd = s:NewTempDir('parse')
    let l:before_qf = string(getqflist())
    let l:items = TaskManager_ParseOutput(['a.c:3:2: error: bad', 'plain line'], '%f:%l:%c: %m', l:cwd)
    call s:AssertEq(len(l:items), 2, 'two items')
    let l:first = l:items[0]
    let l:path = get(l:first, 'filename', '')
    if empty(l:path) && get(l:first, 'bufnr', 0) > 0
        let l:path = bufname(l:first.bufnr)
    endif
    call s:AssertEq(s:Norm(l:path), s:Norm(l:cwd . '/a.c'), 'filename resolved against cwd')
    call s:AssertEq(get(l:first, 'lnum', 0), 3, 'lnum parsed')
    call s:AssertEq(get(l:first, 'col', 0), 2, 'col parsed')
    call s:Assert(stridx(get(l:first, 'text', ''), 'bad') >= 0, 'text parsed')
    call s:AssertEq(get(l:items[1], 'text', ''), 'plain line', 'unmatched line kept')
    call s:AssertEq(string(getqflist()), l:before_qf, 'quickfix list untouched')
    let l:leftover = filter(getbufinfo(), 'fnamemodify(v:val.name, ":t") ==# "a.c"')
    call s:AssertEq(len(l:leftover), 0, 'parser-created buffer cleaned up')
endfunction

function! s:Test_RunMissingCmdRefused() abort
    call s:AssertEq(TaskDefine('user', 'nocmd', {'cwd': '/tmp'}), 1, 'define nocmd')
    let g:tm_test_ret = -1
    let l:out = execute('let g:tm_test_ret = TaskManager_Run("nocmd")')
    call s:AssertEq(g:tm_test_ret, 0, 'run returns 0')
    call s:AssertEq(TaskManager_ActiveName(), '', 'no active task')
    call s:Assert(stridx(l:out, 'has no cmd') >= 0, 'message mentions has no cmd: ' . l:out)
    unlet g:tm_test_ret
endfunction

function! s:Test_RunUnknownRefused() abort
    let g:tm_test_ret = -1
    let l:out = execute('let g:tm_test_ret = TaskManager_Run("nope")')
    call s:AssertEq(g:tm_test_ret, 0, 'unknown returns 0')
    call s:AssertEq(TaskManager_ActiveName(), '', 'no active task')
    call s:Assert(stridx(l:out, 'unknown task') >= 0, 'message mentions unknown task: ' . l:out)
    unlet g:tm_test_ret
endfunction

function! s:Test_ProjectScopePerRoot() abort
    let l:dirA = s:NewTempDir('projA')
    let l:dirB = s:NewTempDir('projB')
    let g:IDE_ENV_PROJ_DATA_PATH = l:dirA
    call s:AssertEq(TaskDefine('user', 'u', {'cmd': 'true'}), 1, 'define user u')
    call s:AssertEq(TaskDefine('project', 'pa', {'cmd': 'a'}), 1, 'define project pa')
    let g:IDE_ENV_PROJ_DATA_PATH = l:dirB
    call s:AssertEq(TaskDefine('project', 'pb', {'cmd': 'b'}), 1, 'define project pb')
    call s:Assert(!empty(TaskManager_Resolve('pb')), 'pb visible in root B')
    call s:AssertEq(TaskManager_Resolve('pa'), {}, 'pa hidden in root B')
    call s:Assert(!empty(TaskManager_Resolve('u')), 'user visible in root B')
    let g:IDE_ENV_PROJ_DATA_PATH = l:dirA
    call s:Assert(!empty(TaskManager_Resolve('pa')), 'pa visible in root A')
    call s:AssertEq(TaskManager_Resolve('pb'), {}, 'pb hidden in root A')
    call s:Assert(!empty(TaskManager_Resolve('u')), 'user visible in root A')
endfunction

function! s:Test_ProjectReloadClearsStale() abort
    let l:dirA = s:NewTempDir('reloadA')
    let l:dirB = s:NewTempDir('reloadB')
    let g:IDE_ENV_PROJ_DATA_PATH = l:dirB
    call s:AssertEq(TaskDefine('project', 'other', {'cmd': 'o'}), 1, 'define other root task')
    let g:IDE_ENV_PROJ_DATA_PATH = l:dirA
    call s:AssertEq(TaskDefine('project', 'old', {'cmd': '1'}), 1, 'define old')
    call s:AssertEq(TaskDefine('project', 'keep', {'cmd': '2'}), 1, 'define keep')
    call s:AssertEq(TaskManager_BeginProjectLoad(TaskManager_ProjectRoot()), 1, 'begin project load')
    call s:AssertEq(TaskDefine('project', 'keep', {'cmd': '3'}), 1, 'redefine keep')
    call s:AssertEq(TaskManager_Resolve('old'), {}, 'stale task cleared')
    call s:AssertEq(TaskManager_Resolve('keep').spec.cmd, '3', 'keep present')
    let g:IDE_ENV_PROJ_DATA_PATH = l:dirB
    call s:Assert(!empty(TaskManager_Resolve('other')), 'other root untouched')
endfunction

function! s:Test_UserConfigFileLoaded() abort
    let l:cfg = s:NewTempDir('usercfg')
    call writefile(["call TaskDefine('user', 'ucmd', {'cmd': 'true'})"], l:cfg . '/TaskManagerUser.vim')
    let g:IDE_ENV_CONFIG_PATH = l:cfg
    execute 'source' fnameescape(s:module_path)
    call s:Assert(!empty(TaskManager_Resolve('ucmd')), 'user config file loaded')
    call s:AssertEq(TaskManager_Resolve('ucmd').scope, 'user', 'user config scope user')
    let g:IDE_ENV_CONFIG_PATH = s:config_dir
    execute 'source' fnameescape(s:module_path)
endfunction

function! s:Test_ListTasksBuffer() abort
    call s:AssertEq(TaskDefine('user', 'build', {'cmd': 'make-user'}), 1, 'define build user')
    call s:AssertEq(TaskManager_ListTasks(), 1, 'TaskManager_ListTasks returns 1')
    let l:buf = bufnr('^' . escape('TaskManager://list', '/') . '$')
    call s:Assert(l:buf > 0, 'TaskManager list buffer exists')
    call s:AssertEq(getbufline(l:buf, 1, '$'), TaskManager_ListRows(), 'list buffer rows match')
    call s:AssertEq(getbufvar(l:buf, '&buftype'), 'nofile', 'nofile buffer')
    call s:AssertEq(getbufvar(l:buf, '&modifiable'), 0, 'buffer not modifiable')
    silent! close!
    silent! execute 'bwipeout! ' . l:buf
endfunction

function! s:Test_RunFromList() abort
    call s:AssertEq(TaskDefine('project', 'nocmd', {'cwd': '/tmp'}), 1, 'define nocmd')
    call s:AssertEq(TaskManager_ListTasks(), 1, 'list tasks')
    let l:buf = bufnr('^' . escape('TaskManager://list', '/') . '$')
    let l:map = maparg('<CR>', 'n', 0, 1)
    call s:Assert(!empty(l:map) && get(l:map, 'buffer', 0) == 1, 'buffer-local Enter mapping')
    call s:Assert(stridx(get(l:map, 'rhs', ''), 'TaskManager_RunFromList') >= 0, 'Enter calls RunFromList')
    call setpos('.', [0, 1, 1, 0])
    call s:AssertEq(TaskManager_RunFromList(), 0, 'header line does nothing')
    let l:lnum = 0
    for l:i in range(1, line('$'))
        if get(split(getline(l:i), "\t", 1), 0, '') ==# 'nocmd'
            let l:lnum = l:i
        endif
    endfor
    call s:Assert(l:lnum > 0, 'nocmd row present')
    if l:lnum > 0
        call setpos('.', [0, l:lnum, 1, 0])
        call s:AssertEq(TaskManager_RunFromList(), 0, 'nocmd row refuses to run')
    endif
    call s:AssertEq(bufwinnr(l:buf), -1, 'list window closed after running row')
    silent! execute 'bwipeout! ' . l:buf
endfunction

function! s:Test_StopAndOutputWithoutTask() abort
    call s:AssertEq(TaskManager_Stop(0), 0, 'stop with no active returns 0')
    call s:AssertEq(TaskManager_Stop(1), 0, 'force stop with no active returns 0')
    let g:taskmanager_state.last = {}
    call s:AssertEq(TaskManager_OpenOutput(), 0, 'output with no last returns 0')
endfunction

function! s:Test_Complete_CommandDefined() abort
    call s:AssertEq(exists(':TaskRun'), 2, 'TaskRun exists')
    call s:AssertEq(exists(':TaskList'), 2, 'TaskList exists')
    call s:AssertEq(exists(':TaskStop'), 2, 'TaskStop exists')
    call s:AssertEq(exists(':TaskOutput'), 2, 'TaskOutput exists')
    call s:AssertEq(exists('*TaskDefine'), 1, 'TaskDefine function exists')
endfunction

function! s:Test_NvimChunkSplitting() abort
    call s:AssertEq(TaskManager_NvimChunk(['abc'], ''), ['abc', []], 'single partial chunk')
    call s:AssertEq(TaskManager_NvimChunk(['abc', ''], ''), ['', ['abc']], 'complete line chunk')
    call s:AssertEq(TaskManager_NvimChunk(['l1', 'l2', ''], ''), ['', ['l1', 'l2']], 'multiple lines')
    call s:AssertEq(TaskManager_NvimChunk(['cd', ''], 'ab'), ['', ['abcd']], 'continuation completed')
    call s:AssertEq(TaskManager_NvimChunk(['cd'], 'ab'), ['abcd', []], 'continuation still partial')
endfunction

function! s:Test_OpenOutputQuickfix() abort
    call setqflist([], ' ', {'title': 'Task: t', 'items': [{'filename': '/tmp/tm_a.c', 'lnum': 1, 'text': 'x'}]})
    let l:task_id = get(getqflist({'id': 0}), 'id', 0)
    call setqflist([], ' ', {'title': 'Other', 'items': []})
    let g:taskmanager_state.last = {'name': 't', 'mode': 'quickfix', 'qfid': l:task_id}
    call s:AssertEq(TaskManager_OpenOutput(), 1, 'opens task quickfix list')
    call s:AssertEq(get(getqflist({'id': 0}), 'id', 0), l:task_id, 'task list is current')
    silent! cclose
    call setqflist([], ' ', {'title': 'Other2', 'items': []})
    let l:cur_before = get(getqflist({'id': 0}), 'id', 0)
    let g:taskmanager_state.last.qfid = 999999
    call s:AssertEq(TaskManager_OpenOutput(), 0, 'stale qfid rejected')
    call s:AssertEq(get(getqflist({'id': 0}), 'id', 0), l:cur_before, 'current list restored on failure')
    silent! execute 'bwipeout! /tmp/tm_a.c'
endfunction

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Runner
""""""""""""""""""""""""""""""""""""""""""""""""""""""

let s:all_tests = ['ScopeValidation',
    \ 'NameValidation',
    \ 'SpecValidation',
    \ 'SameScopeReplace',
    \ 'DefaultsAndReset',
    \ 'MergeScalarFields',
    \ 'MergeEnvPerKey',
    \ 'ResolveScopeAndShadow',
    \ 'ListRowsSorted',
    \ 'BuildArgv',
    \ 'ProjectRootResolution',
    \ 'ResolveCwd',
    \ 'Completion',
    \ 'PickerLines',
    \ 'ReloadPersistence',
    \ 'ParseOutputResolvesCwd',
    \ 'RunMissingCmdRefused',
    \ 'RunUnknownRefused',
    \ 'ProjectScopePerRoot',
    \ 'ProjectReloadClearsStale',
    \ 'UserConfigFileLoaded',
    \ 'ListTasksBuffer',
    \ 'RunFromList',
    \ 'StopAndOutputWithoutTask',
    \ 'Complete_CommandDefined',
    \ 'NvimChunkSplitting',
    \ 'OpenOutputQuickfix',
    \ ]

for s:t in s:all_tests
    let s:fn = function('s:Test_' . s:t)
    let g:IDE_ENV_CONFIG_PATH = s:config_dir
    let g:IDE_ENV_PROJ_DATA_PATH = s:proj_data_dir
    try
        call TaskManager_Reset()
    catch
        call add(s:failure_log, 'reset before ' . s:t . ': ' . v:exception)
    endtry
    try
        call s:fn()
    catch
        let s:tests_run += 1
        let s:tests_failed += 1
        silent! echo 'FAIL: ' . s:t . ' — exception: ' . v:exception . ' at ' . v:throwpoint
        call add(s:failure_log, s:t . ' (exception): ' . v:exception . ' at ' . v:throwpoint)
    endtry
endfor

if s:tests_failed > 0 && empty(s:failure_log)
    call add(s:failure_log, '(see :messages above for "FAIL:" lines)')
endif

execute 'cd ' . fnameescape(s:orig_cwd)
if empty(s:orig_config_path)
    silent! unlet g:IDE_ENV_CONFIG_PATH
else
    let g:IDE_ENV_CONFIG_PATH = s:orig_config_path
endif
if empty(s:orig_proj_data)
    silent! unlet g:IDE_ENV_PROJ_DATA_PATH
else
    let g:IDE_ENV_PROJ_DATA_PATH = s:orig_proj_data
endif
silent! call delete(s:base_tmp, 'rf')

let &cpoptions = s:save_cpo

let s:summary_msg = 'TaskManager tests: ' . s:tests_passed . ' passed, ' . s:tests_failed . ' failed (' . s:tests_run . ' total)'
call writefile([s:summary_msg] + s:failure_log, '_test_summary.txt')

if s:tests_failed > 0
    cquit!
else
    qall!
endif
