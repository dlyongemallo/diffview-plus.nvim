-- Covers `Job:sync` and related code paths when `uv.spawn` cannot create the
-- process (missing executable, deleted `cwd`, ...). These scenarios used to
-- raise through the coroutine machinery; the job must now report the failure
-- through the normal callback/exit-code channel so background refreshes racing
-- against a torn-down repo do not spew "Error executing luv callback".

local async = require("diffview.async")
local Job = require("diffview.job").Job
local utils = require("diffview.utils")

local await = async.await

describe("diffview.job spawn failure", function()
  it("reports a missing executable as a non-zero sync result, not a throw", function()
    local job = Job({
      command = "diffview-definitely-not-a-real-binary-xyz",
      args = {},
      log_opt = { silent = true },
    })

    local ok, err = job:sync()

    assert.False(ok)
    assert.is_string(err)
    assert.is_true(job:is_done())
    assert.equals(-1, job.code)
    assert.equals(0, #job.stdout)
    assert.equals(0, #job.stderr)
  end)

  it("reports a missing cwd as a non-zero sync result", function()
    local gone = vim.fn.tempname()
    -- Never created on disk, so the spawn's `chdir` step fails.
    local job = Job({
      command = "git",
      args = { "status" },
      cwd = gone,
      log_opt = { silent = true },
    })

    local ok = job:sync()

    assert.False(ok)
    assert.is_true(job:is_done())
    assert.equals(-1, job.code)
  end)

  it("still fires `on_exit` listeners when the spawn fails", function()
    local fired = { ok = nil, err = nil }
    local job = Job({
      command = "diffview-definitely-not-a-real-binary-xyz",
      args = {},
      log_opt = { silent = true },
    })
    job:on_exit(function(_, success, err_msg)
      fired.ok = success
      fired.err = err_msg
    end)

    job:sync()

    assert.False(fired.ok)
    assert.is_string(fired.err)
  end)

  it("lets `utils.job` report a failed spawn rather than propagate an error", function()
    local ok, out_or_err, code, stderr = pcall(function()
      return utils.job(
        { "diffview-definitely-not-a-real-binary-xyz" },
        { log_opt = { silent = true } }
      )
    end)

    assert.True(ok, "utils.job must not throw on spawn failure: " .. tostring(out_or_err))
    assert.is_table(out_or_err)
    assert.equals(0, #out_or_err)
    assert.is_number(code)
    assert.True(code ~= 0)
    assert.is_table(stderr)
  end)

  it("awaits cleanly when the spawn fails inside an async context", function()
    local result = {}

    local done = false
    async.void(function()
      local job = Job({
        command = "diffview-definitely-not-a-real-binary-xyz",
        args = {},
        log_opt = { silent = true },
      })
      result.ok = await(job)
      done = true
    end)()

    assert.True(vim.wait(5000, function()
      return done
    end, 10))
    assert.False(result.ok)
  end)
end)
