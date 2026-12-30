local async = require("diffview.async")
local config = require("diffview.config")
local control = require("diffview.control")
local File = require("diffview.vcs.file").File
local GitRev = require("diffview.vcs.adapters.git.rev").GitRev
local RevType = require("diffview.vcs.rev").RevType
local helpers = require("diffview.tests.helpers")

local Signal = control.Signal

describe("diffview.vcs.file", function()
  it("uses the null buffer when a conflict stage blob is missing", function()
    local show_called = false

    local adapter = {
      ctx = {
        toplevel = vim.uv.cwd(),
        dir = vim.uv.cwd(),
      },
      file_blob_hash = function(_, _, rev_arg)
        assert.equals(":2", rev_arg)
        return nil
      end,
      is_binary = function()
        return false
      end,
      show = function(_, _, _, callback)
        show_called = true
        callback(nil, { "unexpected" })
      end,
    }

    local file = File({
      adapter = adapter,
      path = "README.md",
      kind = "conflicting",
      rev = GitRev(RevType.STAGE, 2),
    })

    local bufnr = async.await(file:create_buffer())

    assert.equals(File._get_null_buffer(), bufnr)
    assert.False(show_called)
  end)

  it(
    "cleans up outside a fast event when the content fails to load",
    helpers.async_test(function()
      local adapter = {
        ctx = { toplevel = vim.uv.cwd(), dir = vim.uv.cwd() },
        is_binary = function()
          return false
        end,
        -- Fail from a libuv callback, as a job does.
        show = async.wrap(function(_, _, _, callback)
          local timer = assert(vim.uv.new_timer())
          timer:start(0, 0, function()
            timer:close()
            callback({ "show broke" })
          end)
        end),
      }
      local file = File({
        adapter = adapter,
        path = "failing.txt",
        kind = "working",
        rev = GitRev(RevType.COMMIT, string.rep("a", 40)),
      })

      local ok, err = async.pawait(file.create_buffer, file)

      assert.is_false(ok)
      assert.truthy(tostring(err):find("show broke", 1, true))
      assert.is_false(vim.in_fast_event())
      for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
        assert.is_nil(vim.api.nvim_buf_get_name(bufnr):find("failing.txt", 1, true))
      end
    end)
  )

  it("adopts a stale `diffview://null` in a tab's only window without raising E444", function()
    -- Regression: `_get_null_buffer` used to call `utils.wipe_named_buffer`
    -- when `nvim_buf_set_name` collided with an existing `diffview://null`
    -- buffer. `wipe_named_buffer` closes every window showing that buffer,
    -- which throws E444 when the stale buffer occupies the only window in
    -- the current tabpage. The function now adopts the existing buffer.
    local null_buf = File._get_null_buffer()

    -- Stage the scenario: a fresh tab whose only window displays the null
    -- buffer, mimicking a stale `diffview://null` from a previous session.
    vim.cmd("tabnew")
    local tab = vim.api.nvim_get_current_tabpage()
    vim.api.nvim_set_current_buf(null_buf)

    -- Drop the cached singleton so `_get_null_buffer` re-runs the
    -- adoption path against the still-named buffer.
    File.NULL_FILE.bufnr = nil

    local ok, adopted = pcall(File._get_null_buffer)

    assert.is_true(ok)
    assert.equals(null_buf, adopted)
    assert.is_true(vim.api.nvim_tabpage_is_valid(tab))

    if vim.api.nvim_tabpage_is_valid(tab) then
      vim.api.nvim_set_current_tabpage(tab)
      vim.cmd("tabclose")
    end
  end)

  it("does not probe binary-ness for a nulled file", function()
    -- A deleted file's gone `LOCAL` path makes `is_binary` false-positive; a
    -- nulled side must not be probed (its result is unused).
    local is_binary_called = false

    local adapter = {
      ctx = {
        toplevel = vim.uv.cwd(),
        dir = vim.uv.cwd(),
      },
      is_binary = function()
        is_binary_called = true
        return true -- simulate the deleted-working-tree-path false positive
      end,
    }

    local file = File({
      adapter = adapter,
      path = "deleted.txt",
      kind = "working",
      rev = GitRev(RevType.LOCAL),
      nulled = true,
    })

    local bufnr = async.await(file:create_buffer())

    assert.False(is_binary_called)
    assert.is_not_true(file.binary)
    assert.equals(File._get_null_buffer(), bufnr)
  end)

  it(
    "bails out of create_buffer if deactivated before produce_data",
    helpers.async_test(function()
      local show_called = false

      local adapter = {
        ctx = {
          toplevel = vim.uv.cwd(),
          dir = vim.uv.cwd(),
        },
        is_binary = function()
          return false
        end,
        show = async.wrap(function(_, _, _, callback)
          show_called = true
          callback(nil, { "some data" })
        end),
      }

      local file = File({
        adapter = adapter,
        path = "README.md",
        kind = "working",
        rev = GitRev(RevType.COMMIT, "abc1234"),
      })

      -- Deactivate the file before create_buffer runs.
      file.active = false

      local ok, err = async.pawait(file.create_buffer, file)

      assert.False(ok)
      assert.is_string(err)
      assert.is_not_nil(err:find(File.CANCELLED, 1, true))
      -- produce_data (and thus show) should never have been called.
      assert.False(show_called)
      assert.is_nil(file.bufnr)
    end)
  )

  it(
    "bails out of create_buffer if deactivated during produce_data",
    helpers.async_test(function()
      local yield_signal = Signal("yield")
      local produce_data_started = Signal("produce_data_started")
      local show_called = false

      local adapter = {
        ctx = {
          toplevel = vim.uv.cwd(),
          dir = vim.uv.cwd(),
        },
        is_binary = function()
          return false
        end,
        show = async.wrap(function(_, _, _, callback)
          show_called = true
          produce_data_started:send()
          async.await(yield_signal)
          callback(nil, { "some data" })
        end),
      }

      local file = File({
        adapter = adapter,
        path = "README.md",
        kind = "working",
        rev = GitRev(RevType.COMMIT, "abc1234"),
      })

      -- Capture results from the thread so we can assert outside it.
      -- Assertions inside async.void coroutines fail silently.
      local thread_ok, thread_err

      local create_buffer_thread = async.void(function()
        thread_ok, thread_err = async.pawait(file.create_buffer, file)
      end)

      create_buffer_thread()

      -- Wait for produce_data to start, confirming the show job was invoked.
      async.await(produce_data_started)
      assert.is_not_nil(file.bufnr)
      assert.is_true(vim.api.nvim_buf_is_valid(file.bufnr))
      local pre_cancel_bufnr = file.bufnr

      -- Deactivate the file while produce_data is yielded, then resume it.
      file.active = false
      yield_signal:send()

      -- Let the thread finish.
      async.await(async.scheduler())

      -- The pre-allocated buffer should have been cleaned up.
      assert.is_true(show_called)
      assert.False(thread_ok)
      assert.is_string(thread_err)
      assert.is_not_nil(thread_err:find(File.CANCELLED, 1, true))
      assert.is_nil(file.bufnr)
      assert.is_false(vim.api.nvim_buf_is_valid(pre_cancel_bufnr))
    end)
  )

  describe("diffview:// buffer guards", function()
    local file_counter = 0
    local created_files = {}

    ---Create a File with a COMMIT rev whose create_buffer succeeds.
    ---Uses a unique path each time so buffers are not reused across tests.
    ---@return vcs.File
    local function make_commit_file()
      file_counter = file_counter + 1

      local adapter = {
        ctx = {
          toplevel = vim.uv.cwd(),
          dir = vim.uv.cwd(),
        },
        is_binary = function()
          return false
        end,
        show = async.wrap(function(_, _, _, callback)
          callback(nil, { "line1", "line2" })
        end),
      }

      local file = File({
        adapter = adapter,
        path = "test_guard_" .. file_counter .. ".txt",
        kind = "working",
        rev = GitRev(RevType.COMMIT, "abc1234"),
      })
      table.insert(created_files, file)
      return file
    end

    after_each(function()
      for _, file in ipairs(created_files) do
        File.safe_delete_buf(file.bufnr)
      end
      created_files = {}
    end)

    it(
      "sets autoformat=false on diffview:// buffers",
      helpers.async_test(function()
        local file = make_commit_file()
        async.await(file:create_buffer())

        assert.is_not_nil(file.bufnr)
        assert.is_false(vim.b[file.bufnr].autoformat)
      end)
    )

    it(
      "registers an LspAttach autocmd on diffview:// buffers",
      helpers.async_test(function()
        local file = make_commit_file()
        async.await(file:create_buffer())

        assert.is_not_nil(file.bufnr)
        local aus = vim.api.nvim_get_autocmds({ event = "LspAttach", buffer = file.bufnr })
        assert.is_true(#aus > 0)
      end)
    )

    local function with_shadowed_vim_lsp(f)
      local orig = vim.lsp
      vim.lsp = setmetatable({}, {
        __index = function(_, k)
          error("simulated vim.lsp lazy-load failure for " .. tostring(k))
        end,
      })
      local ok, err = pcall(f)
      vim.lsp = orig
      return ok, err
    end

    it(
      "LspAttach callback contains vim.lsp lazy-load failures",
      helpers.async_test(function()
        local file = make_commit_file()
        async.await(file:create_buffer())

        -- Intercept the scheduled callback so we can invoke it under the
        -- shadowed `vim.lsp` instead of racing the event loop.
        local scheduled
        local orig_schedule = vim.schedule
        vim.schedule = function(f)
          scheduled = f
        end

        vim.api.nvim_exec_autocmds("LspAttach", {
          buffer = file.bufnr,
          data = { client_id = 1 },
        })

        vim.schedule = orig_schedule
        assert.is_function(scheduled)

        local ok, err = with_shadowed_vim_lsp(scheduled)

        assert.is_true(
          ok,
          "LspAttach scheduled callback let a vim.lsp error escape: " .. tostring(err)
        )
      end)
    )

    it(
      "attach_buffer contains vim.lsp lazy-load failures for non-LOCAL revs",
      helpers.async_test(function()
        local file = make_commit_file()
        async.await(file:create_buffer())

        local ok, err = with_shadowed_vim_lsp(function()
          file:attach_buffer()
        end)

        assert.is_true(ok, "File:attach_buffer let a vim.lsp error escape: " .. tostring(err))

        file:detach_buffer()
      end)
    )

    it(
      "detach_buffer contains vim.lsp lazy-load failures for non-LOCAL revs",
      helpers.async_test(function()
        local file = make_commit_file()
        async.await(file:create_buffer())
        file:attach_buffer()

        local ok, err = with_shadowed_vim_lsp(function()
          file:detach_buffer()
        end)

        assert.is_true(ok, "File:detach_buffer let a vim.lsp error escape: " .. tostring(err))
      end)
    )

    it(
      "sets buftype=acwrite on stage-0 diffview:// buffers",
      helpers.async_test(function()
        file_counter = file_counter + 1

        local adapter = {
          ctx = {
            toplevel = vim.uv.cwd(),
            dir = vim.uv.cwd(),
          },
          is_binary = function()
            return false
          end,
          show = async.wrap(function(_, _, _, callback)
            callback(nil, { "line1", "line2" })
          end),
          file_blob_hash = function()
            return "abcdef1234"
          end,
        }

        local file = File({
          adapter = adapter,
          path = "test_guard_" .. file_counter .. ".c",
          kind = "working",
          rev = GitRev(RevType.STAGE, 0),
        })
        table.insert(created_files, file)

        async.await(file:create_buffer())

        assert.is_not_nil(file.bufnr)
        -- Stage-0 buffers write via BufWriteCmd, so buftype must be "acwrite"
        -- rather than "" to prevent LSP clients and plugins (e.g. LazyVim)
        -- from treating them as normal files.
        assert.equals("acwrite", vim.bo[file.bufnr].buftype)
        assert.is_true(vim.bo[file.bufnr].modifiable)
      end)
    )

    describe("large_file_threshold", function()
      local original_config

      before_each(function()
        original_config = vim.deepcopy(config.get_config())
      end)

      after_each(function()
        if original_config then
          config.setup(original_config)
          original_config = nil
        end
      end)

      it(
        "sets diffview_disable_ts flag when buffer exceeds threshold",
        helpers.async_test(function()
          config.setup({ large_file_threshold = 5 })

          local lines = {}
          for i = 1, 10 do
            lines[i] = "line " .. i
          end

          file_counter = file_counter + 1
          local adapter = {
            ctx = {
              toplevel = vim.uv.cwd(),
              dir = vim.uv.cwd(),
            },
            is_binary = function()
              return false
            end,
            show = async.wrap(function(_, _, _, callback)
              callback(nil, lines)
            end),
          }

          local file = File({
            adapter = adapter,
            path = "test_large_" .. file_counter .. ".txt",
            kind = "working",
            rev = GitRev(RevType.COMMIT, "abc1234"),
          })
          table.insert(created_files, file)
          async.await(file:create_buffer())

          assert.is_not_nil(file.bufnr)
          assert.is_true(vim.b[file.bufnr].diffview_disable_ts)
        end)
      )

      it(
        "does not set diffview_disable_ts flag when buffer is under threshold",
        helpers.async_test(function()
          config.setup({ large_file_threshold = 100 })

          file_counter = file_counter + 1
          local adapter = {
            ctx = {
              toplevel = vim.uv.cwd(),
              dir = vim.uv.cwd(),
            },
            is_binary = function()
              return false
            end,
            show = async.wrap(function(_, _, _, callback)
              callback(nil, { "line1", "line2" })
            end),
          }

          local file = File({
            adapter = adapter,
            path = "test_small_" .. file_counter .. ".txt",
            kind = "working",
            rev = GitRev(RevType.COMMIT, "abc1234"),
          })
          table.insert(created_files, file)
          async.await(file:create_buffer())

          assert.is_not_nil(file.bufnr)
          assert.is_nil(vim.b[file.bufnr].diffview_disable_ts)
        end)
      )
    end)
  end)

  -- `is_valid()` must require `loaded`, not just a `bufnr`, so that a
  -- concurrent caller arriving mid-load doesn't proceed with an empty
  -- placeholder buffer. Concurrent callers on the same File instance
  -- await the in-flight load via `_loading` and share its outcome.
  describe("loaded flag and concurrent create_buffer coordination", function()
    it("starts with loaded=false; flips to true after content is populated", function()
      local file = File({
        adapter = {
          ctx = { toplevel = vim.uv.cwd(), dir = vim.uv.cwd() },
          is_binary = function()
            return false
          end,
          show = async.wrap(function(_, _, _, callback)
            callback(nil, { "content" })
          end),
        },
        path = "loaded_initial.txt",
        kind = "working",
        rev = GitRev(RevType.COMMIT, "abc1234"),
      })

      assert.is_false(file.loaded)
      assert.is_false(file:is_valid())

      async.await(file:create_buffer())
      assert.is_true(file.loaded)
      assert.is_true(file:is_valid())

      File.safe_delete_buf(file.bufnr)
    end)

    it("NULL_FILE is loaded so callers checking is_valid() accept it", function()
      assert.is_true(File.NULL_FILE.loaded)
    end)

    it(
      "concurrent caller waits for the in-flight create_buffer and gets the same bufnr",
      helpers.async_test(function()
        local yield_signal = Signal("yield_concurrent")
        local produce_data_started = Signal("produce_data_started_concurrent")
        local show_call_count = 0

        local adapter = {
          ctx = { toplevel = vim.uv.cwd(), dir = vim.uv.cwd() },
          is_binary = function()
            return false
          end,
          show = async.wrap(function(_, _, _, callback)
            show_call_count = show_call_count + 1
            produce_data_started:send()
            async.await(yield_signal)
            callback(nil, { "concurrent_line1", "concurrent_line2" })
          end),
        }

        local file = File({
          adapter = adapter,
          path = "concurrent_load.txt",
          kind = "working",
          rev = GitRev(RevType.COMMIT, "abc1234"),
        })

        -- First caller starts the load. It will yield inside `show`.
        local first_bufnr, second_bufnr
        local first_done, second_done = false, false
        local first_thread = async.void(function()
          first_bufnr = async.await(file:create_buffer())
          first_done = true
        end)
        first_thread()

        -- Wait until the first caller is mid-load: bufnr created, content
        -- not yet populated. `is_valid()` must report false here.
        async.await(produce_data_started)
        local mid_load_bufnr = file.bufnr
        assert.is_not_nil(mid_load_bufnr)
        assert.is_true(vim.api.nvim_buf_is_valid(mid_load_bufnr))
        assert.is_false(file.loaded)
        assert.is_false(file:is_valid()) -- the load-not-done guard
        assert.is_not_nil(file._loading)

        -- Second caller starts mid-load. It should see `_loading` and
        -- await rather than racing through.
        local second_thread = async.void(function()
          second_bufnr = async.await(file:create_buffer())
          second_done = true
        end)
        second_thread()
        async.await(async.scheduler())
        assert.is_false(second_done) -- still waiting on the in-flight load
        assert.equals(1, show_call_count) -- and didn't restart the show job

        -- Release the in-flight load. Both callers settle with the same bufnr.
        yield_signal:send()
        vim.wait(2000, function()
          return first_done and second_done
        end, 5)

        assert.is_true(first_done)
        assert.is_true(second_done)
        assert.equals(mid_load_bufnr, first_bufnr)
        assert.equals(mid_load_bufnr, second_bufnr)
        assert.is_true(file.loaded)
        assert.equals(1, show_call_count) -- exactly one git show, shared

        File.safe_delete_buf(file.bufnr)
      end)
    )

    it(
      "concurrent caller propagates cancellation when the in-flight load is cancelled",
      helpers.async_test(function()
        local yield_signal = Signal("yield_cancel")
        local produce_data_started = Signal("produce_data_started_cancel")

        local adapter = {
          ctx = { toplevel = vim.uv.cwd(), dir = vim.uv.cwd() },
          is_binary = function()
            return false
          end,
          show = async.wrap(function(_, _, _, callback)
            produce_data_started:send()
            async.await(yield_signal)
            callback(nil, { "cancel_line" })
          end),
        }

        local file = File({
          adapter = adapter,
          path = "concurrent_cancel.txt",
          kind = "working",
          rev = GitRev(RevType.COMMIT, "abc1234"),
        })

        local first_ok, first_err
        local first_thread = async.void(function()
          first_ok, first_err = async.pawait(file.create_buffer, file)
        end)
        first_thread()

        async.await(produce_data_started)

        -- Concurrent caller arrives mid-load.
        local second_ok, second_err
        local second_thread = async.void(function()
          second_ok, second_err = async.pawait(file.create_buffer, file)
        end)
        second_thread()
        async.await(async.scheduler())

        -- Cancel the in-flight load by deactivating the file, then let
        -- the yielded `show` resume so the first caller hits the
        -- post-produce_data cancellation branch.
        file.active = false
        yield_signal:send()

        vim.wait(2000, function()
          return first_ok ~= nil and second_ok ~= nil
        end, 5)

        assert.is_false(first_ok)
        assert.is_string(first_err)
        assert.is_not_nil(first_err:find(File.CANCELLED, 1, true))

        -- The second caller must also see the failure, not return a
        -- half-built bufnr.
        assert.is_false(second_ok)
        assert.is_string(second_err)
        assert.is_not_nil(second_err:find(File.CANCELLED, 1, true))
        assert.is_false(file.loaded)
      end)
    )

    it(
      "waiter receives the in-flight load's original error message",
      helpers.async_test(function()
        local yield_signal = Signal("yield_err")
        local produce_data_started = Signal("produce_data_started_err")
        local distinctive_err = "produce_data exploded: something specific"

        local adapter = {
          ctx = { toplevel = vim.uv.cwd(), dir = vim.uv.cwd() },
          is_binary = function()
            return false
          end,
          show = async.wrap(function(_, _, _, callback)
            produce_data_started:send()
            async.await(yield_signal)
            callback({ distinctive_err })
          end),
        }

        local file = File({
          adapter = adapter,
          path = "concurrent_err.txt",
          kind = "working",
          rev = GitRev(RevType.COMMIT, "abc1234"),
        })

        local first_ok, first_err
        local first_thread = async.void(function()
          first_ok, first_err = async.pawait(file.create_buffer, file)
        end)
        first_thread()

        async.await(produce_data_started)

        local second_ok, second_err
        local second_thread = async.void(function()
          second_ok, second_err = async.pawait(file.create_buffer, file)
        end)
        second_thread()
        async.await(async.scheduler())

        yield_signal:send()

        vim.wait(2000, function()
          return first_ok ~= nil and second_ok ~= nil
        end, 5)

        assert.is_false(first_ok)
        assert.is_string(first_err)
        assert.is_not_nil(first_err:find(distinctive_err, 1, true))

        -- The waiter must see the in-flight load's original message,
        -- not a generic "Concurrent buffer load failed" placeholder.
        assert.is_false(second_ok)
        assert.is_string(second_err)
        assert.is_not_nil(second_err:find(distinctive_err, 1, true))
      end)
    )

    it(
      "wipes the freshly-created buffer when produce_data fails",
      helpers.async_test(function()
        local adapter = {
          ctx = { toplevel = vim.uv.cwd(), dir = vim.uv.cwd() },
          is_binary = function()
            return false
          end,
          show = async.wrap(function(_, _, _, callback)
            callback({ "boom" })
          end),
        }

        local file = File({
          adapter = adapter,
          path = "produce_data_failure.txt",
          kind = "working",
          rev = GitRev(RevType.COMMIT, "abc1234"),
        })

        local ok, err = async.pawait(file.create_buffer, file)

        assert.is_false(ok)
        assert.is_string(err)
        assert.is_not_nil(err:find("boom", 1, true))
        -- The half-built `diffview://` buffer must not survive: otherwise
        -- a retry would find it via `find_named_buffer` and short-circuit
        -- with empty content.
        assert.is_nil(file.bufnr)
        assert.is_false(file.loaded)
      end)
    )

    it(
      "errors when find_named_buffer returns an unmarked buffer",
      helpers.async_test(function()
        -- Anchor on the production-computed buffer name by letting a
        -- successful run create it, then deliberately unset the marker
        -- to simulate a stale placeholder.
        local rev = GitRev(RevType.COMMIT, "abc1234567")
        local cwd = vim.uv.cwd()
        local adapter = {
          ctx = { toplevel = cwd, dir = cwd },
          is_binary = function()
            return false
          end,
          show = async.wrap(function(_, _, _, callback)
            callback(nil, { "first" })
          end),
        }

        local first = File({
          adapter = adapter,
          path = "unmarked.txt",
          kind = "working",
          rev = rev,
        })

        local bufnr = async.await(first:create_buffer())
        assert.is_not_nil(bufnr)
        assert.is_true(vim.b[bufnr].diffview_loaded)

        vim.b[bufnr].diffview_loaded = nil

        local second = File({
          adapter = adapter,
          path = "unmarked.txt",
          kind = "working",
          rev = rev,
        })

        local ok, err = async.pawait(second.create_buffer, second)
        assert.is_false(ok)
        assert.is_string(err)
        assert.is_not_nil(err:find("unloaded", 1, true))
        -- The second File should not have adopted the unmarked buffer.
        assert.is_nil(second.bufnr)
        assert.is_false(second.loaded)

        pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
      end)
    )

    it(
      "reuses a marked buffer when a second File resolves to the same fullname",
      helpers.async_test(function()
        local rev = GitRev(RevType.COMMIT, "abc1234567")
        local adapter = {
          ctx = { toplevel = vim.uv.cwd(), dir = vim.uv.cwd() },
          is_binary = function()
            return false
          end,
          show = async.wrap(function(_, _, _, callback)
            callback(nil, { "shared" })
          end),
        }

        local first = File({
          adapter = adapter,
          path = "shared_loaded.txt",
          kind = "working",
          rev = rev,
        })
        local first_bufnr = async.await(first:create_buffer())
        assert.is_not_nil(first_bufnr)
        assert.is_true(vim.b[first_bufnr].diffview_loaded)

        local second = File({
          adapter = adapter,
          path = "shared_loaded.txt",
          kind = "working",
          rev = rev,
        })
        local second_bufnr = async.await(second:create_buffer())

        assert.equals(first_bufnr, second_bufnr)
        assert.is_true(second.loaded)

        pcall(vim.api.nvim_buf_delete, first_bufnr, { force = true })
      end)
    )
  end)

  -- Regression: project-scanning plugins (LSP, file managers, fzf-lua warm
  -- caches, ...) can register a buffer by name without loading its
  -- contents. `_create_local_buffer` reuses any buffer whose name matches
  -- the file path, so without a `bufload` guard it would hand the inline
  -- renderer an empty bufnr -- producing zero hunks and stranding the
  -- cursor at line 1 of an apparently-empty buffer.
  describe("LOCAL rev with a pre-existing unloaded buffer", function()
    local tmpdir, tmpfile, prelim

    before_each(function()
      tmpdir = vim.fn.tempname()
      vim.fn.mkdir(tmpdir, "p")
      tmpfile = tmpdir .. "/working_unloaded.txt"
      vim.fn.writefile({ "line 1", "line 2", "line 3" }, tmpfile)
      prelim = nil
    end)

    after_each(function()
      if prelim then
        pcall(vim.api.nvim_buf_delete, prelim, { force = true })
      end
      vim.fn.delete(tmpdir, "rf")
    end)

    it("loads content into a pre-existing unloaded buffer", function()
      -- Mimic a project-scanning plugin that adds the file to the buffer
      -- list without ever loading it.
      prelim = vim.fn.bufadd(tmpfile)
      assert.is_true(prelim > 0)
      assert.is_false(vim.api.nvim_buf_is_loaded(prelim))

      local adapter = {
        ctx = { toplevel = tmpdir, dir = tmpdir },
        is_binary = function()
          return false
        end,
        on_local_buffer_reused = function() end,
      }

      local file = File({
        adapter = adapter,
        path = "working_unloaded.txt",
        absolute_path = tmpfile,
        kind = "working",
        rev = GitRev(RevType.LOCAL),
      })

      async.await(file:create_buffer())

      assert.equals(prelim, file.bufnr)
      assert.is_true(vim.api.nvim_buf_is_loaded(file.bufnr))
      assert.equals(3, vim.api.nvim_buf_line_count(file.bufnr))
    end)
  end)

  describe("disable_codelens on attach/detach", function()
    local has_nvim_0_12 = vim.fn.has("nvim-0.12") == 1
    local bufs
    local files
    local orig_global_codelens

    local function codelens_guard_autocmds()
      local ok, aus = pcall(vim.api.nvim_get_autocmds, {
        group = "diffview_codelens_guard",
        event = "LspAttach",
      })
      return ok and aus or {}
    end

    local function make_local_file(existing_bufnr)
      local bufnr = existing_bufnr or vim.api.nvim_create_buf(false, true)
      if not existing_bufnr then
        bufs[#bufs + 1] = bufnr
      end
      local adapter = {
        ctx = { toplevel = vim.uv.cwd(), dir = vim.uv.cwd() },
        is_binary = function()
          return false
        end,
      }
      local file = File({
        adapter = adapter,
        path = "codelens_test.lua",
        kind = "working",
        rev = GitRev(RevType.LOCAL),
      })
      file.bufnr = bufnr
      file.loaded = true
      files[#files + 1] = file
      return file, bufnr
    end

    before_each(function()
      bufs = {}
      files = {}
      -- Neovim 0.12 has no public API to unset the global flag once toggled
      -- between tests; snapshot it here for test isolation.
      orig_global_codelens = vim.g._lsp_enabled_codelens
      vim.g._lsp_enabled_codelens = nil
    end)

    after_each(function()
      for _, file in ipairs(files) do
        pcall(file.detach_buffer, file)
      end
      for _, bufnr in ipairs(bufs) do
        File.attached[bufnr] = nil
        if vim.api.nvim_buf_is_valid(bufnr) then
          pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
        end
      end
      vim.g._lsp_enabled_codelens = orig_global_codelens
    end)

    if has_nvim_0_12 then
      it("disables per-buffer code lenses on attach and restores them on detach", function()
        local file, bufnr = make_local_file()
        vim.lsp.codelens.enable(true, { bufnr = bufnr })
        assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))

        file:attach_buffer(false, {
          keymaps = {},
          disable_diagnostics = false,
          disable_codelens = true,
          saved_keymaps = {},
        })

        assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))

        file:detach_buffer()

        assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))
      end)

      it("does not enable code lenses on detach when they were not enabled beforehand", function()
        local file, bufnr = make_local_file()
        assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))

        file:attach_buffer(false, {
          keymaps = {},
          disable_diagnostics = false,
          disable_codelens = true,
          saved_keymaps = {},
        })

        assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))

        file:detach_buffer()

        assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))
      end)

      it(
        "preserves prior state and avoids duplicate LspAttach guards on repeated attach",
        function()
          local file, bufnr = make_local_file()
          vim.lsp.codelens.enable(true, { bufnr = bufnr })

          local attach_opt = {
            keymaps = {},
            disable_diagnostics = false,
            disable_codelens = true,
            saved_keymaps = {},
          }
          file:attach_buffer(false, attach_opt)
          file:attach_buffer(true, attach_opt)

          assert.equals(1, #codelens_guard_autocmds())
          assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))

          file:detach_buffer()

          assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))
          assert.equals(0, #codelens_guard_autocmds())
        end
      )

      it("disables code lenses enabled late via LspAttach and restores them on detach", function()
        local file, bufnr = make_local_file()
        assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))

        -- Simulate a user's LspAttach autocmd enabling code lenses per buffer.
        local user_au = vim.api.nvim_create_autocmd("LspAttach", {
          buffer = bufnr,
          callback = function(ev)
            vim.lsp.codelens.enable(true, { bufnr = ev.buf })
          end,
        })

        file:attach_buffer(false, {
          keymaps = {},
          disable_diagnostics = false,
          disable_codelens = true,
          saved_keymaps = {},
        })

        -- Intercept `vim.schedule` so we can run the deferred callback deterministically.
        local scheduled = {}
        local orig_schedule = vim.schedule
        vim.schedule = function(fn)
          scheduled[#scheduled + 1] = fn
        end

        vim.api.nvim_exec_autocmds("LspAttach", {
          buffer = bufnr,
          data = { client_id = 1 },
        })
        vim.schedule = orig_schedule

        -- User callback enabled code lenses before the scheduled guard ran.
        assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))
        assert.is_true(#scheduled > 0)

        for _, fn in ipairs(scheduled) do
          fn()
        end

        assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))

        pcall(vim.api.nvim_del_autocmd, user_au)
        file:detach_buffer()

        assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))
        assert.equals(0, #codelens_guard_autocmds())
      end)

      it(
        "disables code lenses enabled by a scheduled LspAttach registered after the guard",
        helpers.async_test(function()
          local file, bufnr = make_local_file()
          assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))

          file:attach_buffer(false, {
            keymaps = {},
            disable_diagnostics = false,
            disable_codelens = true,
            saved_keymaps = {},
          })

          -- Registered after Diffview's guard and schedules enablement, so its
          -- scheduled callback is queued behind Diffview's first-turn check.
          local late_au = vim.api.nvim_create_autocmd("LspAttach", {
            buffer = bufnr,
            callback = vim.schedule_wrap(function(ev)
              vim.lsp.codelens.enable(true, { bufnr = ev.buf })
            end),
          })

          vim.api.nvim_exec_autocmds("LspAttach", {
            buffer = bufnr,
            data = { client_id = 1 },
          })

          -- Wait for the late scheduled callback and the second-turn guard.
          local ok = vim.wait(2000, function()
            local attached = File.attached[bufnr]
            return attached ~= nil
              and attached.codelens_restore == "buffer"
              and not vim.lsp.codelens.is_enabled({ bufnr = bufnr })
          end, 10)

          assert.is_true(ok, "expected guard to suppress late scheduled LspAttach enablement")
          assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))

          pcall(vim.api.nvim_del_autocmd, late_au)
          file:detach_buffer()

          assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))
        end)
      )

      it(
        "disables code lenses enabled by a scheduled client on_attach callback",
        helpers.async_test(function()
          local file, bufnr = make_local_file()
          assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))

          file:attach_buffer(false, {
            keymaps = {},
            disable_diagnostics = false,
            disable_codelens = true,
            saved_keymaps = {},
          })

          local client_id = vim.lsp.start({
            name = "diffview-codelens-test",
            cmd = function()
              return {
                request = function(method, _, callback)
                  if method == "initialize" then
                    callback(nil, { capabilities = { codeLensProvider = {} } })
                  elseif method == "textDocument/codeLens" then
                    callback(nil, {})
                  else
                    callback(nil, vim.NIL)
                  end
                  return true, 1
                end,
                notify = function() end,
                is_closing = function()
                  return false
                end,
                terminate = function() end,
              }
            end,
            on_attach = vim.schedule_wrap(function(_, attached_buf)
              vim.lsp.codelens.enable(true, { bufnr = attached_buf })
            end),
          }, { bufnr = bufnr })

          assert.is_not_nil(client_id)

          -- Wait for initialization, on_attach, and the second-turn guard.
          local ok = vim.wait(2000, function()
            local attached = File.attached[bufnr]
            return attached ~= nil
              and attached.codelens_restore == "buffer"
              and not vim.lsp.codelens.is_enabled({ bufnr = bufnr })
          end, 10)

          assert.is_true(
            ok,
            "expected guard to suppress code lenses enabled in scheduled on_attach"
          )
          assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))

          file:detach_buffer()

          assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))

          local client = vim.lsp.get_client_by_id(client_id)
          if client then
            client:stop(true)
          end
        end)
      )

      it(
        "leaves code lenses enabled and skips LspAttach guard when disable_codelens is false",
        function()
          local file, bufnr = make_local_file()
          vim.lsp.codelens.enable(true, { bufnr = bufnr })

          file:attach_buffer(false, {
            keymaps = {},
            disable_diagnostics = false,
            disable_codelens = false,
            saved_keymaps = {},
          })

          assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))
          assert.equals(0, #codelens_guard_autocmds())

          file:detach_buffer()

          assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))
        end
      )

      it(
        "does not let an inactive view's teardown restore another view's shared LOCAL buffer",
        function()
          local file1, bufnr = make_local_file()
          local file2 = make_local_file(bufnr)
          vim.lsp.codelens.enable(true, { bufnr = bufnr })

          local attach_opt = {
            keymaps = {},
            disable_diagnostics = false,
            disable_codelens = true,
            saved_keymaps = {},
          }

          -- View 1 attaches, then detaches on tab leave; View 2 attaches the same buffer.
          file1:attach_buffer(false, attach_opt)
          file1:detach_buffer()
          file2:attach_buffer(false, attach_opt)
          assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))

          -- Closing inactive View 1 calls `file1:destroy()` -> `file1:detach_buffer()`.
          file1:destroy()

          assert.is_not_nil(File.attached[bufnr])
          assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))
          assert.equals(1, #codelens_guard_autocmds())

          -- Only detaching View 2 restores code lenses and clears the guard.
          file2:detach_buffer()

          assert.is_nil(File.attached[bufnr])
          assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))
          assert.equals(0, #codelens_guard_autocmds())
        end
      )

      it("contains vim.lsp lazy-load failures during attach and detach", function()
        local file, bufnr = make_local_file()
        local orig_lsp = vim.lsp
        vim.lsp = setmetatable({}, {
          __index = function(_, k)
            error("simulated vim.lsp lazy-load failure for " .. tostring(k))
          end,
        })

        local ok_attach, err_attach = pcall(function()
          file:attach_buffer(false, {
            keymaps = {},
            disable_diagnostics = false,
            disable_codelens = true,
            saved_keymaps = {},
          })
        end)

        -- Mark `codelens_restore` to exercise the detach restore path too.
        if File.attached[bufnr] then
          File.attached[bufnr].codelens_restore = "buffer"
        end

        local ok_detach, err_detach = pcall(function()
          file:detach_buffer()
        end)
        vim.lsp = orig_lsp

        assert.is_true(
          ok_attach,
          "attach_buffer let a vim.lsp error escape: " .. tostring(err_attach)
        )
        assert.is_true(
          ok_detach,
          "detach_buffer let a vim.lsp error escape: " .. tostring(err_detach)
        )
      end)

      it(
        "disables globally enabled code lenses only on the attached buffer and restores global inheritance on detach",
        function()
          local file, bufnr = make_local_file()
          local other_bufnr = vim.api.nvim_create_buf(false, true)
          bufs[#bufs + 1] = other_bufnr

          vim.lsp.codelens.enable(true)
          assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))
          assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = other_bufnr }))

          file:attach_buffer(false, {
            keymaps = {},
            disable_diagnostics = false,
            disable_codelens = true,
            saved_keymaps = {},
          })

          assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))
          assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = other_bufnr }))

          file:detach_buffer()

          assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))

          -- Verify the buffer still inherits global toggles rather than holding a sticky override.
          vim.lsp.codelens.enable(false)
          assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))
          vim.lsp.codelens.enable(true)
          assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))
        end
      )

      it("honours a global disable that occurred while the buffer was attached", function()
        local file, bufnr = make_local_file()

        vim.lsp.codelens.enable(true)
        assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))

        file:attach_buffer(false, {
          keymaps = {},
          disable_diagnostics = false,
          disable_codelens = true,
          saved_keymaps = {},
        })
        assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))

        -- User globally disables code lenses while the diff view is open.
        vim.lsp.codelens.enable(false)

        file:detach_buffer()

        assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))

        -- Subsequent global re-enablement still applies to the buffer.
        vim.lsp.codelens.enable(true)
        assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))
      end)

      it(
        "suppresses global code lenses enabled via an unrelated buffer's LspAttach",
        helpers.async_test(function()
          local file, bufnr = make_local_file()
          local other_bufnr = vim.api.nvim_create_buf(false, true)
          bufs[#bufs + 1] = other_bufnr

          assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))

          file:attach_buffer(false, {
            keymaps = {},
            disable_diagnostics = false,
            disable_codelens = true,
            saved_keymaps = {},
          })

          -- Simulate a user's LspAttach callback on another buffer enabling code lenses globally.
          local other_au = vim.api.nvim_create_autocmd("LspAttach", {
            buffer = other_bufnr,
            callback = function()
              vim.lsp.codelens.enable(true)
            end,
          })

          vim.api.nvim_exec_autocmds("LspAttach", {
            buffer = other_bufnr,
            data = { client_id = 1 },
          })

          local ok = vim.wait(2000, function()
            local attached = File.attached[bufnr]
            return attached ~= nil
              and attached.codelens_restore == "global"
              and not vim.lsp.codelens.is_enabled({ bufnr = bufnr })
          end, 10)

          pcall(vim.api.nvim_del_autocmd, other_au)

          assert.is_true(ok, "expected shared LspAttach guard to suppress globally enabled lenses")
          assert.is_false(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))
          assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = other_bufnr }))

          file:detach_buffer()

          assert.is_true(vim.lsp.codelens.is_enabled({ bufnr = bufnr }))
          assert.equals(0, #codelens_guard_autocmds())
        end)
      )
    else
      it("is a safe no-op on Neovim < 0.12", function()
        local file = make_local_file()

        assert.has_no.errors(function()
          file:attach_buffer(false, {
            keymaps = {},
            disable_diagnostics = false,
            disable_codelens = true,
            saved_keymaps = {},
          })
        end)
        assert.equals(0, #codelens_guard_autocmds())

        assert.has_no.errors(function()
          file:detach_buffer()
        end)
      end)
    end
  end)

  describe("NullAdapter scratch LOCAL buffer guard", function()
    local NullAdapter = require("diffview.vcs.adapters.null").NullAdapter
    local NullRev = require("diffview.vcs.adapters.null.rev").NullRev
    local created_bufs = {}
    local cleanup_dirs = {}
    local original_config

    local function lsp_guard_autocmds(bufnr)
      local ok, aus = pcall(vim.api.nvim_get_autocmds, {
        group = "diffview_lsp_guard",
        event = "LspAttach",
        buffer = bufnr,
      })
      return ok and aus or {}
    end

    local function make_project_tmpdir()
      local dir = vim.uv.cwd()
        .. "/.tests-file-scratch-guard-"
        .. vim.fn.getpid()
        .. "-"
        .. math.random(1e9)
      vim.fn.mkdir(dir, "p")
      table.insert(cleanup_dirs, dir)
      return dir
    end

    before_each(function()
      original_config = vim.deepcopy(config.get_config())
      config.setup({ view = { scratch_guard = "auto" } })
    end)

    after_each(function()
      for _, bufnr in ipairs(created_bufs) do
        if vim.api.nvim_buf_is_valid(bufnr) then
          pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
        end
      end
      created_bufs = {}
      for _, d in ipairs(cleanup_dirs) do
        vim.fn.delete(d, "rf")
      end
      cleanup_dirs = {}
      config.setup(original_config)
    end)

    it(
      "installs LspAttach guard and autoformat=false before BufReadPost for scratch LOCAL files",
      helpers.async_test(function()
        local scratch = vim.fn.tempname()
        vim.fn.mkdir(scratch, "p")
        table.insert(cleanup_dirs, scratch)
        local path = scratch .. "/edit.txt"
        vim.fn.writefile({ "local x = 1" }, path)

        local seen_autoformat_on_read
        local read_au = vim.api.nvim_create_autocmd("BufReadPost", {
          pattern = path,
          callback = function(ev)
            seen_autoformat_on_read = vim.b[ev.buf].autoformat
          end,
        })

        local adapter = NullAdapter.create({ toplevel = scratch })
        local file = File({
          adapter = adapter,
          path = path,
          kind = "working",
          rev = NullRev(RevType.LOCAL),
        })

        local bufnr = async.await(file:create_buffer())
        table.insert(created_bufs, bufnr)
        pcall(vim.api.nvim_del_autocmd, read_au)

        assert.is_false(seen_autoformat_on_read)
        assert.is_false(vim.b[bufnr].autoformat)
        assert.equals(1, #lsp_guard_autocmds(bufnr))
      end)
    )

    it(
      "detaches LSP clients on LspAttach for guarded LOCAL buffers",
      helpers.async_test(function()
        local scratch = vim.fn.tempname()
        vim.fn.mkdir(scratch, "p")
        table.insert(cleanup_dirs, scratch)
        local path = scratch .. "/lsp_detach.txt"
        vim.fn.writefile({ "local x = 1" }, path)

        local adapter = NullAdapter.create({ toplevel = scratch })
        local file = File({
          adapter = adapter,
          path = path,
          kind = "working",
          rev = NullRev(RevType.LOCAL),
        })

        local bufnr = async.await(file:create_buffer())
        table.insert(created_bufs, bufnr)

        local detached = {}
        local orig_detach = vim.lsp.buf_detach_client
        vim.lsp.buf_detach_client = function(b, cid)
          table.insert(detached, { buf = b, client_id = cid })
        end

        vim.api.nvim_exec_autocmds("LspAttach", {
          buffer = bufnr,
          data = { client_id = 42 },
        })

        local ok = vim.wait(1000, function()
          return #detached == 1
        end, 10)
        vim.lsp.buf_detach_client = orig_detach

        assert.is_true(ok, "expected LspAttach guard to detach client 42")
        assert.equals(bufnr, detached[1].buf)
        assert.equals(42, detached[1].client_id)
      end)
    )

    it(
      "does not guard non-scratch LOCAL files under default 'auto' mode",
      helpers.async_test(function()
        local proj = make_project_tmpdir()
        local path = proj .. "/real.txt"
        vim.fn.writefile({ "local x = 1" }, path)

        local adapter = NullAdapter.create({ toplevel = proj })
        local file = File({
          adapter = adapter,
          path = path,
          kind = "working",
          rev = NullRev(RevType.LOCAL),
        })

        local bufnr = async.await(file:create_buffer())
        table.insert(created_bufs, bufnr)

        assert.is_nil(vim.b[bufnr].autoformat)
        assert.equals(0, #lsp_guard_autocmds(bufnr))
      end)
    )

    it(
      "guards non-scratch LOCAL files when scratch_guard=true and detaches already-attached LSP clients",
      helpers.async_test(function()
        local proj = make_project_tmpdir()
        local path = proj .. "/preloaded.txt"
        vim.fn.writefile({ "local x = 1" }, path)

        -- Pre-load the buffer so `_create_local_buffer` takes the reuse path.
        local existing = vim.fn.bufadd(path)
        vim.fn.bufload(existing)
        table.insert(created_bufs, existing)

        local detached = {}
        local orig_get_clients = vim.lsp.get_clients
        local orig_detach = vim.lsp.buf_detach_client
        vim.lsp.get_clients = function(filter)
          if filter and filter.bufnr == existing then
            return { { id = 7 }, { id = 9 } }
          end
          return {}
        end
        vim.lsp.buf_detach_client = function(b, cid)
          table.insert(detached, { buf = b, client_id = cid })
        end

        local adapter = NullAdapter.create({ toplevel = proj, scratch_guard = true })
        local file = File({
          adapter = adapter,
          path = path,
          kind = "working",
          rev = NullRev(RevType.LOCAL),
        })

        local ok, bufnr = pcall(function()
          return async.await(file:create_buffer())
        end)
        vim.lsp.get_clients = orig_get_clients
        vim.lsp.buf_detach_client = orig_detach

        assert.is_true(ok, tostring(bufnr))
        assert.equals(existing, bufnr)
        assert.is_false(vim.b[bufnr].autoformat)
        assert.equals(1, #lsp_guard_autocmds(bufnr))
        assert.equals(2, #detached)
        assert.equals(7, detached[1].client_id)
        assert.equals(9, detached[2].client_id)
      end)
    )

    it(
      "does not guard scratch LOCAL files when scratch_guard=false",
      helpers.async_test(function()
        local scratch = vim.fn.tempname()
        vim.fn.mkdir(scratch, "p")
        table.insert(cleanup_dirs, scratch)
        local path = scratch .. "/unguarded.txt"
        vim.fn.writefile({ "local x = 1" }, path)

        local adapter = NullAdapter.create({ toplevel = scratch, scratch_guard = false })
        local file = File({
          adapter = adapter,
          path = path,
          kind = "working",
          rev = NullRev(RevType.LOCAL),
        })

        local bufnr = async.await(file:create_buffer())
        table.insert(created_bufs, bufnr)

        assert.is_nil(vim.b[bufnr].autoformat)
        assert.equals(0, #lsp_guard_autocmds(bufnr))
      end)
    )

    it(
      "is idempotent on repeated buffer reuse and preserves autoformat=false after detach_buffer",
      helpers.async_test(function()
        local scratch = vim.fn.tempname()
        vim.fn.mkdir(scratch, "p")
        table.insert(cleanup_dirs, scratch)
        local path = scratch .. "/reuse.txt"
        vim.fn.writefile({ "local x = 1" }, path)

        local adapter = NullAdapter.create({ toplevel = scratch })
        local f1 = File({
          adapter = adapter,
          path = path,
          kind = "working",
          rev = NullRev(RevType.LOCAL),
        })
        local bufnr1 = async.await(f1:create_buffer())
        table.insert(created_bufs, bufnr1)

        -- Attach and detach (simulates `<Tab>` moving to another entry before `:wqa`).
        f1:attach_buffer()
        f1:detach_buffer()
        assert.is_false(vim.b[bufnr1].autoformat)
        assert.equals(1, #lsp_guard_autocmds(bufnr1))

        -- A second `File` reusing the same buffer must not stack autocmds.
        local f2 = File({
          adapter = adapter,
          path = path,
          kind = "working",
          rev = NullRev(RevType.LOCAL),
        })
        local bufnr2 = async.await(f2:create_buffer())
        assert.equals(bufnr1, bufnr2)
        assert.equals(1, #lsp_guard_autocmds(bufnr2))
      end)
    )

    it(
      "does not guard LOCAL buffers for non-NullAdapter VCS adapters even under /tmp",
      helpers.async_test(function()
        local scratch = vim.fn.tempname()
        vim.fn.mkdir(scratch, "p")
        table.insert(cleanup_dirs, scratch)
        local path = scratch .. "/vcs_repo_file.txt"
        vim.fn.writefile({ "local x = 1" }, path)

        local VCSAdapter = require("diffview.vcs.adapter").VCSAdapter
        local vcs_adapter = setmetatable({
          ctx = { toplevel = scratch, dir = scratch },
          is_binary = function()
            return false
          end,
          on_local_buffer_reused = function() end,
        }, { __index = VCSAdapter })

        local file = File({
          adapter = vcs_adapter,
          path = "vcs_repo_file.txt",
          kind = "working",
          rev = GitRev(RevType.LOCAL),
        })

        local bufnr = async.await(file:create_buffer())
        table.insert(created_bufs, bufnr)

        assert.is_nil(vim.b[bufnr].autoformat)
        assert.equals(0, #lsp_guard_autocmds(bufnr))
      end)
    )

    it(
      "releases LOCAL guard and restores original autoformat only when the last owner is destroyed",
      helpers.async_test(function()
        local proj = make_project_tmpdir()
        local path = proj .. "/shared.txt"
        vim.fn.writefile({ "hello" }, path)

        -- Pre-load with an explicit `autoformat = true` to verify restoration.
        local existing = vim.fn.bufadd(path)
        vim.fn.bufload(existing)
        vim.b[existing].autoformat = true
        table.insert(created_bufs, existing)

        local adapter = NullAdapter.create({ toplevel = proj, scratch_guard = true })
        local f1 = File({
          adapter = adapter,
          path = path,
          kind = "working",
          rev = NullRev(RevType.LOCAL),
        })
        local f2 = File({
          adapter = adapter,
          path = path,
          kind = "working",
          rev = NullRev(RevType.LOCAL),
        })

        local b1 = async.await(f1:create_buffer())
        local b2 = async.await(f2:create_buffer())
        assert.equals(existing, b1)
        assert.equals(existing, b2)
        assert.is_false(vim.b[existing].autoformat)
        assert.equals(1, #lsp_guard_autocmds(existing))

        -- Destroying the first owner keeps the guard active for the second.
        f1:destroy()
        assert.is_false(vim.b[existing].autoformat)
        assert.equals(1, #lsp_guard_autocmds(existing))

        -- Destroying the last owner removes the autocmd and restores `autoformat`.
        f2:destroy()
        assert.is_true(vim.b[existing].autoformat)
        assert.equals(0, #lsp_guard_autocmds(existing))
        assert.is_nil(File._local_guards[existing])
      end)
    )

    it(
      "skips pending scheduled LSP detach if the guard was released before it runs",
      helpers.async_test(function()
        local scratch = vim.fn.tempname()
        vim.fn.mkdir(scratch, "p")
        table.insert(cleanup_dirs, scratch)
        local path = scratch .. "/pending_detach.txt"
        vim.fn.writefile({ "hello" }, path)

        local adapter = NullAdapter.create({ toplevel = scratch })
        local file = File({
          adapter = adapter,
          path = path,
          kind = "working",
          rev = NullRev(RevType.LOCAL),
        })

        local bufnr = async.await(file:create_buffer())
        table.insert(created_bufs, bufnr)

        local scheduled
        local orig_schedule = vim.schedule
        vim.schedule = function(f)
          scheduled = f
        end

        vim.api.nvim_exec_autocmds("LspAttach", {
          buffer = bufnr,
          data = { client_id = 99 },
        })
        vim.schedule = orig_schedule
        assert.is_function(scheduled)

        -- Release the guard before the scheduled callback runs.
        file:destroy()
        assert.is_nil(vim.b[bufnr].autoformat)
        assert.equals(0, #lsp_guard_autocmds(bufnr))

        local detached = false
        local orig_detach = vim.lsp.buf_detach_client
        vim.lsp.buf_detach_client = function()
          detached = true
        end
        scheduled()
        vim.lsp.buf_detach_client = orig_detach

        assert.is_false(detached)
      end)
    )

    it(
      "re-applies autoformat=false before reload after :bdelete on a hidden guarded buffer",
      helpers.async_test(function()
        local scratch = vim.fn.tempname()
        vim.fn.mkdir(scratch, "p")
        table.insert(cleanup_dirs, scratch)
        local path = scratch .. "/bdelete_reload.txt"
        vim.fn.writefile({ "hello" }, path)

        local adapter = NullAdapter.create({ toplevel = scratch })
        local file = File({
          adapter = adapter,
          path = path,
          kind = "working",
          rev = NullRev(RevType.LOCAL),
        })

        local bufnr = async.await(file:create_buffer())
        table.insert(created_bufs, bufnr)
        assert.is_true(file:is_valid())
        assert.is_false(vim.b[bufnr].autoformat)
        assert.equals(1, #lsp_guard_autocmds(bufnr))

        -- Simulate the user deleting the hidden scratch buffer with `:bdelete`:
        -- buffer handle stays valid, `b:autoformat` is wiped, and `BufDelete`
        -- invalidates `file.loaded`.
        vim.cmd("bdelete " .. bufnr)
        assert.is_true(vim.api.nvim_buf_is_valid(bufnr))
        assert.is_false(vim.api.nvim_buf_is_loaded(bufnr))
        assert.is_nil(vim.b[bufnr].autoformat)
        assert.is_false(file:is_valid())

        -- Returning to the entry must re-acquire `autoformat = false` before
        -- `BufReadPost` and without duplicating the `LspAttach` autocmd.
        local seen_autoformat_on_reload
        local read_au = vim.api.nvim_create_autocmd("BufReadPost", {
          buffer = bufnr,
          callback = function(ev)
            seen_autoformat_on_reload = vim.b[ev.buf].autoformat
          end,
        })

        local reloaded = async.await(file:create_buffer())
        pcall(vim.api.nvim_del_autocmd, read_au)

        assert.equals(bufnr, reloaded)
        assert.is_true(file:is_valid())
        assert.is_false(seen_autoformat_on_reload)
        assert.is_false(vim.b[bufnr].autoformat)
        assert.equals(1, #lsp_guard_autocmds(bufnr))

        -- Closing the view still releases the guard cleanly.
        file:destroy()
        assert.is_nil(vim.b[bufnr].autoformat)
        assert.equals(0, #lsp_guard_autocmds(bufnr))
        assert.is_nil(File._local_guards[bufnr])
      end)
    )
  end)
end)
