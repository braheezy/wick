const $ = id => document.getElementById(id);
let state, selected = "", tab = "", generation = 0, lastJobs, lastOutput, lastSummary;
function el(tag, text, cls = "") {
  const node = document.createElement(tag);
  node.textContent = text;
  node.className = cls;
  return node;
}
function error(message) {
  $("error").textContent = message;
  $("error").hidden = !message;
}
async function refresh() {
  const version = ++generation;
  try {
    const res = await fetch("/state?" + selected);
    const next = await res.json();
    if (version !== generation) return;
    if (!next.config) {
      error("Previous server running. Restart task compat:queue after active work finishes, then reload to choose a model and effort.");
      $("model").parentElement.hidden = $("effort").parentElement.hidden = true;
      $("run").disabled = true;
    } else if (!state || !state.config) {
      $("model").parentElement.hidden = $("effort").parentElement.hidden = false;
      $("run").disabled = false;
      error("");
      for (const key of ["model","effort"]) {
        for (const value of next.config[key+"s"]) $(key).add(new Option(value, value));
        $(key).value = next.config[key];
      }
    }
    const check = next.check;
    $("autoLabel").hidden = next.autoRebase === undefined;
    $("autoRebase").checked = !!next.autoRebase;
    $("check").disabled = !check || check.state === "Running" ||
      next.jobs.some(j => ["Accepted","Merging"].includes(j.state));
    $("check").textContent = check?.state === "Running" ? "Checking…" : "Check main";
    $("main").className = check?.state || "";
    $("result").hidden = !check?.sha;
    $("status").textContent = check?.sha ? "Compatibility · " + check.state + " · " + check.sha.slice(0,8) : "";
    $("status").className = check?.state === "Passed" ? "Merged" : check?.state || "";
    const output = [check?.log,check?.error].filter(Boolean).join("\n");
    if ($("checkLog").textContent !== output) $("checkLog").textContent = output;
    if (next.limit) $("limit").value = next.limit;
    if (!state || state.main !== next.main) {
      $("main").textContent = "main · " + next.main.slice(0, 8);
      $("scores").replaceChildren();
      for (const [name, rows] of Object.entries(next.scores)) {
        rows.forEach(([n, total], i) => {
          const block = el("div", name + (i ? " flags" : rows.length === 1 ? " fields" : " commands"), "score");
          const line = el("div", " / " + total);
          line.prepend(el("b", n));
          const bar = el("progress", "");
          bar.max = total;
          bar.value = n;
          block.append(line, bar);
          $("scores").append(block);
        });
      }
    }
    if (!state || next.gaps.join() !== state.gaps.join()) {
      $("gaps").replaceChildren(...next.gaps.map(g => new Option(next.groups?.[g]?.join(", ") || g, g)));
    }
    const first = !state;
    state = next;
    if (first || !selected) preview();
    if (first && active().length) return select(active()[0].id);
    if (first) suggest();
    render();
  } catch (e) {
    error("Queue unavailable. Check the local server. " + e.message);
  }
}
async function post(action, options = {}) {
  error("");
  try {
    const res = await fetch("/action", {method:"POST", headers:{"Content-Type":"application/json"},
      body:JSON.stringify({action, id:selected, ...options})});
    if (!res.ok) throw Error((await res.json()).error);
    await refresh();
    return true;
  } catch (e) { error(e.message); return false; }
}
function offlinePassed(job) {
  return job.commit && job.offline === job.commit && !job.resolution;
}
function canVerify(job) {
  return state.verifyWorktree && job.commit && !job.resolution &&
    ((job.state === "Review" && job.unverified && !offlinePassed(job)) ||
     (job.state === "Failed" && job.conflict && job.error?.includes("suite needs fresh evidence")));
}
function displayStatus(job) {
  if (job.state === "Review" && offlinePassed(job)) return "Review · offline passed";
  if (job.state === "Review" && job.unverified) return "Review · unverified";
  return job.state === "Working" && job.conflict ? "Resolving" : job.state;
}
function statusClass(job) {
  if (job.state === "Review") return job.unverified && !offlinePassed(job) ? "Unverified" : "Review";
  return displayStatus(job);
}
function rebaseProgress(job) {
  if (job.phase) return job.phase + " · " + job.target.slice(0,8);
  if (job.conflict && job.base) return "Against main " + job.base.slice(0,8);
  if (job.state !== "Review" || job.resolution) return "";
  if (job.base !== state.main) return state.autoRebase && !job.error
    ? "Waiting to rebase onto " + state.main.slice(0,8) : "Behind main";
  return job.target === job.base ? "Rebased onto " + job.base.slice(0,8) : "";
}
function active() {
  return state.jobs.filter(j => !["Merged","Skipped","Covered"].includes(j.state));
}
function select(id) {
  selected = id;
  state.diff = state.log = "";
  tab = "";
  $("feedback").value = "";
  $("revise").hidden = true;
  lastSummary = lastOutput = null;
  render();
  refresh();
}
function render() {
  const jobs = active(), count = s => state.jobs.filter(j => j.state === s).length;
  const pending = jobs.filter(j => j.state === "Review" && canVerify(j));
  $("verifyPending").hidden = !pending.length;
  $("verifyPending").textContent = "Verify pending (" + pending.length + ")";
  $("verifyPending").onclick = async () => {
    for (const job of pending) await post("verify", {id:job.id, commit:job.commit});
  };
  const resolving = jobs.filter(j => displayStatus(j) === "Resolving").length;
  $("counts").textContent = [(count("Working") - resolving)+" running",count("Queued")+" queued",
    ...(resolving ? [resolving+" resolving"] : []),
    ...(count("Verifying") ? [count("Verifying")+" verifying"] : []),
    ...(count("Rebasing") ? [count("Rebasing")+" rebasing"] : []),
    count("Review")+" to review",count("Merged")+" merged"].join("  ·  ");
  $("pause").hidden = !jobs.length;
  $("pause").textContent = state.limit ? "Pause queue" : "Resume queue";
  $("pause").title = "Pause prevents new feature starts. Conflict resolution continues.";
  $("cancel").hidden = !count("Queued");
  $("cancel").textContent = "Cancel queued (" + count("Queued") + ")";
  $("cancel").disabled = !state.cancelQueued && !!state.limit;
  $("cancel").title = $("cancel").disabled ? "Pause the queue first on this server" : "Keep running agents and reviews";
  $("new").hidden = !selected;
  const key = JSON.stringify([state.jobs, state.main, state.autoRebase, selected]);
  if (key !== lastJobs) {
    lastJobs = key;
    const history = el("details", "");
    history.open = !!$("jobs").querySelector("details[open]");
    history.append(el("summary","History (" + (state.jobs.length - jobs.length) + ")"));
    $("jobs").replaceChildren();
    const conflicts = el("div", "");
    if (state.resolver && jobs.some(j => j.conflict)) {
      conflicts.append(el("strong","Merge conflicts","Resolving"));
      $("jobs").append(conflicts, el("strong","Feature queue"));
    }
    if (!jobs.length) $("jobs").append(el("p","No pending work. Edit the suggested gaps or enter a failing workflow."));
    for (const j of state.jobs) {
      const b = el("button",j.title);
      const status = displayStatus(j);
      const revision = j.resolution ? "staged resolution" : j.commit?.slice(0,8);
      b.prepend(el("small", status + (revision ? " · "+revision : ""),statusClass(j)));
      const progress = rebaseProgress(j);
      if (progress) b.append(el("small",progress,j.phase ? "Rebasing" : ""));
      b.setAttribute("aria-current",j.id === selected);
      b.onclick = () => select(j.id);
      if (!jobs.includes(j)) history.append(b);
      else if (state.resolver && j.conflict) conflicts.append(b);
      else $("jobs").append(b);
    }
    if (history.childElementCount > 1) $("jobs").append(history);
  }
  const job = state.jobs.find(j => j.id === selected);
  $("batch").hidden = !!job;
  $("review").hidden = !job;
  if (!job) return;
  const progress = rebaseProgress(job);
  const summaryKey = JSON.stringify([job, progress]);
  if (summaryKey !== lastSummary) {
    lastSummary = summaryKey;
    const s = job.state;
    const status = displayStatus(job);
    $("summary").replaceChildren(el("p",[status,job.title,job.model,job.effort].join(" · "),statusClass(job)),el("h2",job.subject || job.title));
    if (job.error && !job.resolution) $("summary").append(el("p",job.error,"error"));
    if (s === "Review" && offlinePassed(job)) {
      $("summary").append(el("p","Build and inventory checks passed for this commit. Check main runs full Compose parity. See agent notes for remaining limits.","Review"));
    } else if (s === "Review" && job.unverified) $("summary").append(el("p","Verification incomplete. Review the outstanding checks below.","Unverified"));
    if (s === "Working" && job.resumed) $("summary").append(el("p","Continuing the previous Codex conversation."));
    if (!["Merged","Covered"].includes(s)) $("summary").append(el("code",job.path));
    if (job.scope?.length > 1) {
      const scope = el("details","");
      scope.append(el("summary","Feature scope"),el("pre",job.scope.join("\n")));
      $("summary").append(scope);
    }
    if (job.notes) $("summary").append(el("p",job.notes));
    if (s === "Accepted") $("summary").append(el("p","Waiting for the current check or merge to finish."));
    if (progress) $("summary").append(el("p",progress));
    else if (s === "Merging") $("summary").append(el("p","Merging into local main…"));
    if (job.resolution) {
      $("summary").append(el("p","All conflicts are staged. Mark resolved commits the displayed changes in this worktree. Main stays unchanged."));
      if (job.error) {
        const previous = el("details","");
        previous.append(el("summary","Previous attempt"),el("p",job.error));
        $("summary").append(previous);
      }
    }
    $("actions").replaceChildren();
    function button(label, fn, cls) {
      const b = el("button",label,cls);
      b.onclick = fn;
      $("actions").append(b);
    }
    if (canVerify(job)) button(s === "Failed" ? "Record evidence (full Compose suite)" : "Verify worktree", () => post("verify",{commit:job.commit}),"primary");
    if (job.resolution) {
      button("Mark resolved", () => post("resolved",{resolution:job.resolution}),"primary");
      $("revise").hidden = true;
    } else if (s === "Review") {
      button(job.unverified && !offlinePassed(job) ? "Accept unverified into main" : "Accept into main", () => post("accept",{commit:job.commit}),"primary");
      button("Request changes", () => { $("revise").hidden = false; $("feedback").focus(); });
    } else $("revise").hidden = true;
    if (s === "Failed" || s === "Conflict") {
      button(job.conflict ? "Handle merge conflict" : job.session ? "Resume agent" : "Retry agent", () => post("retry"),"primary");
      if (s === "Failed" && job.session) button("New conversation", () => post("retry",{fresh:true}));
    }
    if (s === "Waiting") {
      $("summary").append(el("p","Waiting for an available agent to resolve this conflict."));
      button("Cancel resolution", () => post("withdraw"));
    }
    if (s === "Working") button("Stop agent", () => post("stop"));
    if (s === "Accepted") button("Withdraw approval", () => post("withdraw"));
    if (["Queued","Failed","Conflict","Review"].includes(s)) button("Skip", () => post("skip"));
  }
  const showDiff = tab !== "log" && !!state.diff;
  $("diff").disabled = !state.diff;
  $("diff").setAttribute("aria-pressed",showDiff);
  $("log").setAttribute("aria-pressed",!showDiff);
  const output = (showDiff ? state.diff : state.log) || "Waiting for output…";
  if (lastOutput !== output) {
    lastOutput = output;
    const box = $("output");
    const bottom = box.scrollHeight - box.clientHeight - box.scrollTop < 20;
    if (showDiff) box.replaceChildren(...output.split("\n").map(line =>
      el("span",line,line.startsWith("+") ? "plus" : line.startsWith("-") ? "minus" : "")));
    else box.textContent = output;
    if (showDiff) box.scrollTop = 0;
    else if (bottom) box.scrollTop = box.scrollHeight;
  }
}
function workKey(line) {
  const text = line.trim().replace(/\s+/g," ");
  const path = state.aliases?.[text] || text;
  const family = state.families?.[path];
  if (family) return "feature: " + family;
  const name = path.replace(/^(feature: |--)/,"");
  const key = "feature: " + (state.flagFamilies?.[name] || name);
  return state.groups?.[key] ? key : path;
}
function preview() {
  if (!state) return;
  const keys = new Set($("tasks").value.split("\n").filter(t => t.trim()).map(workKey));
  const lines = [...keys].map(k => {
    const gaps = state.groups?.[k];
    return gaps ? k + " — " + gaps.join(", ") : k;
  });
  $("scope").textContent = lines.join("\n");
  $("scope").hidden = !lines.length;
}
$("tasks").oninput = preview;
function append(lines) {
  $("tasks").value = [$("tasks").value.trim(), ...lines].filter(Boolean).join("\n");
  preview();
}
function suggest() {
  const lines = $("tasks").value.split("\n");
  const seen = new Set(lines.concat(active().map(j => j.title)).map(workKey));
  const suggestions = state.gaps.filter(g => {
    const cmd = workKey(g);
    if (seen.has(cmd)) return false;
    seen.add(cmd);
    return true;
  });
  append(suggestions.slice(0, 6));
}
function start(batch = "", limit = Number($("limit").value)) {
  return post("start", {batch,limit,model:$("model").value,effort:$("effort").value});
}
$("suggest").onclick = suggest;
$("add").onclick = () => { append([$("gap").value.trim()]); $("gap").value = ""; };
$("new").onclick = () => { select(""); if (!$("tasks").value) suggest(); };
$("run").onclick = async () => {
  const batch = $("tasks").value.trim();
  if (!batch) return error("Enter a feature to queue.");
  if (await start(batch)) {
    const requested = new Set(batch.split("\n").map(workKey));
    const first = active().find(j => requested.has(workKey(j.title)));
    if (!first) return error("These tasks are already covered. Describe a specific missing behavior to reopen the work.");
    $("tasks").value = "";
    select(first.id);
  }
};
$("limit").onchange = () => { if (state.limit) start(); };
$("cancel").onclick = async () => {
  const ids = state.jobs.filter(j => j.state === "Queued").map(j => j.id);
  if (!ids.length || !confirm(`Cancel ${ids.length} queued task(s)? Running agents and reviews will continue.`)) return;
  if (state.cancelQueued) {
    await post("cancelQueued", {ids});
  } else {
    // Support paused batches on the original server without restarting live agents.
    for (const id of ids) {
      if (state.limit || !await post("skip", {id})) break;
    }
  }
};
$("check").onclick = () => post("check");
$("autoRebase").onchange = () => post("autoRebase", {enabled:$("autoRebase").checked});
$("pause").onclick = () => state.limit ? start("",0) : start();
$("send").onclick = () => post("retry",{feedback:$("feedback").value});
for (const id of ["log","diff"]) $(id).onclick = () => {tab = id; render();};
async function poll() {
  await refresh();
  const busy = state?.jobs.some(j => ["Rebasing","Merging","Accepted","Waiting","Working"].includes(j.state));
  setTimeout(poll, busy ? 400 : 1500);
}
poll();
