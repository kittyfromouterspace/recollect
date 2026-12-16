defmodule Recollect.LearningTest do
  use Recollect.DataCase, async: false

  alias Recollect.Learner.Git
  alias Recollect.Learning.Pipeline

  describe "Recollect.Learner (behaviour)" do
    test "Git learner has correct source" do
      assert Git.source() == :git
    end
  end

  describe "Recollect.Learner.Git.extract/1" do
    test "extracts commit into memory format" do
      commit = %{
        sha: "abc123",
        subject: "fix: resolve bug",
        body: "This fixes the bug",
        author: "john@example",
        branch: "main"
      }

      {:ok, extract} = Git.extract(commit)

      assert extract.content =~ "fix: resolve bug"
      assert extract.entry_type == :observation
      assert extract.emotional_valence == :negative
      assert "git" in extract.tags
      assert extract.metadata.commit_sha == "abc123"
    end

    test "extracts feature commit" do
      commit = %{
        sha: "def456",
        subject: "feat: add new feature",
        body: "",
        author: "jane@example",
        branch: "main"
      }

      {:ok, extract} = Git.extract(commit)

      assert extract.entry_type == :note
      assert extract.emotional_valence == :positive
    end

    test "extracts breaking change" do
      commit = %{
        sha: "ghi789",
        subject: "BREAKING: change API",
        body: "",
        author: "dev@example",
        branch: "main"
      }

      {:ok, extract} = Git.extract(commit)

      assert extract.emotional_valence == :negative
    end
  end

  describe "Recollect.Learner.Git.detect_patterns/1" do
    test "detects migration patterns" do
      commits = [
        %{subject: "migrate from webpack to vite", sha: "1"},
        %{subject: "migrate from webpack to vite", sha: "2"}
      ]

      patterns = Git.detect_patterns(commits)

      assert is_list(patterns)
    end
  end

  describe "Recollect.Learning.Pipeline" do
    test "enabled_learners returns configured learners" do
      learners = Pipeline.enabled_learners()
      assert is_list(learners)
      assert Git in learners
    end

    test "enabled? returns boolean" do
      assert is_boolean(Pipeline.enabled?())
    end

    test "run with dry_run returns preview" do
      scope_id = Fixtures.scope_id()

      result = Pipeline.run(scope_id: scope_id, dry_run: true)

      assert is_tuple(result)
    end

    test "run with scope_id and sources works" do
      scope_id = Fixtures.scope_id()

      result =
        Pipeline.run(
          scope_id: scope_id,
          sources: [Git],
          since: "7 days ago"
        )

      assert {:ok, %{results: _}} = result
    end
  end

  describe "Recollect.Learner.Git.fetch_since/2" do
    test "parses commits with multi-line bodies and pipe characters" do
      tmp = Path.join(System.tmp_dir!(), "recollect-git-test-#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)

      on_exit(fn -> File.rm_rf!(tmp) end)

      git!(tmp, ["init", "-q", "-b", "main"])
      File.write!(Path.join(tmp, "note.txt"), "hello")
      git!(tmp, ["add", "note.txt"])

      body = "First line of body.\n\nDetails with a | pipe and\ntrailing newline.\n"

      git!(tmp, [
        "-c",
        "user.name=Test",
        "-c",
        "user.email=test@example.com",
        "commit",
        "-q",
        "--no-gpg-sign",
        "-m",
        "fix(search): handle multi-line bodies",
        "-m",
        body
      ])

      assert {:ok, [commit]} = File.cd!(tmp, fn -> Git.fetch_since("2000-01-01", "scope") end)
      assert commit.subject == "fix(search): handle multi-line bodies"
      assert commit.body =~ "Details with a | pipe"
      assert commit.branch == "main"
    end

    defp git!(dir, args) do
      {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
      out
    end
  end
end
