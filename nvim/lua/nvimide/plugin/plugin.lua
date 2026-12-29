---@class nvimide.core: nvimide.plugin
local M = {}

M.version = "0.1"

---@class NvimideOptions
local defaults = {
    plugin_path = "~/.vim/plugins/",
}


---@type NvimideOptions
local options = defaults
----------------------------------------------------------------
----    Utility
----------------------------------------------------------------
function has_value(array, pattern)
    for _, value in pairs(array) do
        if value == pattern then 
            return true 
        end
    end
    return false 
end

----------------------------------------------------------------
----    Setup
----------------------------------------------------------------
function M.init()
    -- TODO, Add support for lazy.nvim loading
    local vim_plugin_path = options.plugin_path

    -- vim.opt.runtimepath:prepend(vim_plugin_path .. "lazy.nvim")
    vim.opt.runtimepath:append(vim_plugin_path .. "lazy.nvim")

    -- Example using a list of specs with the default options
    vim.g.mapleader = " " -- Make sure to set `mapleader` before lazy so your mappings are correct
    vim.g.maplocalleader = "\\" -- Same for `maplocalleader`
    local lazy_plugin = {
        --[[
        { "LazyVim/LazyVim", import = "lazyvim.plugins" },
        -- import any extras modules here
        -- { import = "lazyvim.plugins.extras.lang.typescript" },
        -- { import = "lazyvim.plugins.extras.lang.json" },
        -- { import = "lazyvim.plugins.extras.ui.mini-animate" },
        -- import/override with your plugins
        { import = "plugins" },
        --]]

        -- Direct load, it's related to UI drawing.
        { "vim-ide"          , dir = vim_plugin_path .. "vim-ide"          , lazy = false   , module = false } ,
        { "lightline.vim"    , dir = vim_plugin_path .. "lightline.vim"    , lazy = false } ,

        -- Library, will be load with other plugins.
        { "QFEnter"      , dir = vim_plugin_path .. "QFEnter"      , lazy = true} ,

        -- Command plugins
        { "nerdtree"        , dir = vim_plugin_path .. "nerdtree"        , cmd = "NERDTreeToggle" }       ,
        { "Colorizer"       , dir = vim_plugin_path .. "Colorizer"       , cmd = {"ColorToggle"} }        ,
        { "cctree"          , dir = vim_plugin_path .. "cctree"          , cmd = {"CCTreeWindowToggle"    , "CCTreeLoadDB"     , "CCTreeLoadXRefDB" , "CCTreeLoadBufferUsingTag" , "CCTreeTraceForward" , "CCTreeTraceReverse"} } ,
        { "ctrlp"           , dir = vim_plugin_path .. "ctrlp"           , cmd = {"CtrlP"} }              ,
        { "tabular"         , dir = vim_plugin_path .. "tabular"         , cmd = {"Tabularize"} }         ,
        { "vim-bookmarks"   , dir = vim_plugin_path .. "vim-bookmarks"   , cmd = {"BookmarkToggle"        , "BookmarkLoad"     , "BookmarkSave"} }  ,
        { "tcomment"        , dir = vim_plugin_path .. "tcomment"        , cmd = {"TComment"              , "TCommentInline"   , "TCommentBlock"} } ,
        { "vim-startuptime" , dir = vim_plugin_path .. "vim-startuptime" , cmd = "StartupTime" }          ,
        -- { "gitgutter"       , dir = vim_plugin_path .. "gitgutter"       , cmd = {"GitGutterEnable"} }    ,
        { "bufexplorer"     , dir = vim_plugin_path .. "bufexplorer"     , cmd = { "ToggleBufExplorer" }} ,
        { "vim-fugitive"    , dir = vim_plugin_path .. "vim-fugitive"    , cmd = {"Git"}}                 ,
        { "vim-highlighter" , dir = vim_plugin_path .. "vim-highlighter" , cmd = {"HI"}}                  ,

        -- With Event
        { "tagbar"       , dir = vim_plugin_path .. "tagbar"       , event = "BufEnter" , cmd = {"TagbarToggle"}} ,
        { "vim-easygrep" , dir = vim_plugin_path .. "vim-easygrep" , event = "VeryLazy" , cmd = "Grep"            , } ,
        -- With setup
        { "cscope_maps.nvim" , dir = vim_plugin_path .. "cscope_maps.nvim" , cmd = {"Cscope" , "Cs" , "CCTreeLoadDB" , "CCTreeLoadXRefDB" , "CCTreeLoadBufferUsingTag"} ,
        dependencies = {
            "QFEnter",
        },
        config = function()
            require("cscope_maps").setup()
        end},

        -- filetype load
        { "OmniCppComplete"            , dir = vim_plugin_path .. "OmniCppComplete"            , ft = {"cpp"       , "c"} } ,
        { "ale"                        , dir = vim_plugin_path .. "ale"                        , ft = {"sh"        , "cpp"  , "c"}   , cmd = "ALEEnable" } ,
        { "vim-cpp-enhanced-highlight" , dir = vim_plugin_path .. "vim-cpp-enhanced-highlight" , ft = {"cpp"       , "c"} } ,
        { "vim-python-pep8-indent"     , dir = vim_plugin_path .. "vim-python-pep8-indent"     , ft = {"python"} } ,

        -- with key
        { "vim-visual-multi" , dir = vim_plugin_path .. "vim-visual-multi" ,
        keys = {
            { "<C-n>", "<Plug>(VM-Find-Under)", desc = "VM-Find-Under", mode = {"n"} },
            { "<C-n>", "<Plug>(VM-Find-Subword-Under)", desc = "VM-Find-Subword-Under", mode = {"v"} },
        },},
        { "vim-surround" , dir = vim_plugin_path .. "vim-surround",
        keys = {
            { "cs", "<Plug>Csurround", desc = "Csurround", mode = {"n"} },
            { "cS", "<Plug>CSurround", desc = "Csurround", mode = {"n"} },
            { "ds", " <Plug>Dsurround", desc = "Csurround", mode = {"n"} },
        },},

        -- VeryLazy load, there is no way to load this plugins, so load it on VeryLazy
        { "gitgutter"    , dir = vim_plugin_path .. "gitgutter"    , lazy = true , event = "VeryLazy",
        config = function()
            vim.api.nvim_exec("GitGutterEnable", false)
        end},


        -- Others
        -- { "srcexpl"         , dir = vim_plugin_path .. "srcexpl"         , lazy = true , cmd = {"SrcExplRefresh"        , "SrcExplToggle"} } ,
        -- Online Projects.
        {
            "amitds1997/remote-nvim.nvim",
            version = "*", -- Pin to GitHub releases
            dependencies = {
                "nvim-lua/plenary.nvim", -- For standard functions
                "MunifTanjim/nui.nvim", -- To build the plugin UI
                "nvim-telescope/telescope.nvim", -- For picking b/w different remote methods
            },
            cmd = {"RemoteInfo", "RemoteStart"},
            config = true,
            lazy = true,
            event = "VeryLazy"
        },
        {
            'axkirillov/unified.nvim',
            lazy = false,
            dependencies = {
                  'stevearc/dressing.nvim',
            },
            keys = {
                { ']g', function() require('unified.navigation').next_hunk() end , desc = 'Unified: next hunk'   } ,
                { '[g', function() require('unified.navigation').previous_hunk() end , desc = 'Unified: previous hunk' } ,
            },
            opts = {
                signs = {
                    add = "│",
                    delete = "│",
                    change = "│",
                },
                highlights = {
                    add = "DiffAdd",
                    delete = "DiffDelete",
                    change = "DiffChange",
                },
                line_symbols = {
                    add = "+",
                    delete = "-",
                    change = "~",
                },
                auto_refresh = true, -- Whether to automatically refresh diff when buffer changes
                -- When true, showing a diff moves the cursor to the first changed hunk -- both
                -- when opening a file from the tree and when :Unified runs on the current
                -- buffer. Set false to leave the cursor where it is.
                jump_to_first_hunk = true,
                -- When true, :Unified opens its diff view (the content window and the file
                -- tree) in a new tab, leaving your current window layout untouched. `:Unified
                -- -t` forces this for a single invocation regardless of this setting.
                tab = false,
                file_tree = {
                    enabled = true, -- When false, :Unified does not open the tree; the diff is shown for the current buffer.
                    width = 30, -- Width of the tree window (columns, or a 0-1 fraction of the editor width)
                    filename_first = true, -- Show filename before directory path (Snacks backend only)
                    -- When true, :Unified moves the cursor into the tree on open.
                    -- When false, focus stays in your buffer. Either way the current buffer's diff is shown.
                    focus = false,
                },
            },
        },
        {
            'MeanderingProgrammer/render-markdown.nvim',
            lazy = true,
            event = "VeryLazy",
            dependencies = {
                'nvim-tree/nvim-web-devicons',
            },
            ft = { "markdown", "Avante" },
            opts = {
                file_types = { "markdown", "Avante" },
                code = {
                    -- don't hide ``` for code block.
                    border = 'thick',
                },
            },
        },
    }

    ----    Plugins Impls
    ----------------------------------------------------------------
    local lsp = require('nvimide.plugin.lsp').setup(options)
    table.insert(lazy_plugin, lsp.get_impl())

    local cmp = require('nvimide.plugin.completion').setup(options)
    table.insert(lazy_plugin, cmp.get_impl(vim.g.IDE_CFG_IMPL_COMPLETION))

    local llm = require('nvimide.plugin.llm').setup(options)
    table.insert(lazy_plugin, llm.get_impl(vim.g.IDE_CFG_IMPL_LLM))

    ----    Plugins Opions
    ----------------------------------------------------------------
    local lazy_opts = {
        defaults = {
            -- By default, only LazyVim plugins will be lazy-loaded. Your custom plugins will load during startup.
            -- If you know what you're doing, you can set this to `true` to have all your custom plugins lazy-loaded by default.
            lazy = true,
            -- It's recommended to leave version=false for now, since a lot the plugin that support versioning,
            -- have outdated releases, which may break your Neovim install.
            version = false, -- always use the latest git commit
            -- version = "*", -- try installing the latest stable version for plugins that support semver
        },
        -- install = { colorscheme = { "tokyonight", "habamax" } },
        checker = { enabled = false }, -- automatically check for plugin updates
        performance = {
            cache = {
                enabled = true,
            },
            reset_packpath = true, -- reset the package path to improve startup time
            rtp = {
                reset = true, -- reset the runtime path to $VIMRUNTIME and your config directory
                ---@type string[]
                paths = {}, -- add any custom paths here that you want to includes in the rtp
                ---@type string[] list any plugins you want to disable here
                disabled_plugins = {
                    "gzip",
                    -- "matchit",
                    -- "matchparen",
                    -- "netrwPlugin",
                    "tarPlugin",
                    "tohtml",
                    "tutor",
                    "zipPlugin",
                },
            },
        },
    }

    -- print(vim.inspect(vim.opt.runtimepath))
    require("lazy").setup(lazy_plugin, lazy_opts)
    -- print(vim.inspect(vim.opt.runtimepath))
end

---@param opts? NvimideOptions
function M.setup(opts)
    options = vim.tbl_deep_extend("force", defaults, opts or {})
    -- print("nvimide plugin setup")
    M.init()
end

return M
