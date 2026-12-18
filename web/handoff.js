"use strict";

const handoffDialog = el("handoffDialog");
let handoff = null;

function handoffStatus(text, warning = false) {
  const label = handoffDialog.querySelector(".dialogStatus");
  label.textContent = text;
  label.classList.toggle("warning", warning);
}

async function beginHandoff({ id, notice }) {
  if (handoffDialog.open) return;
  const flow = { notice, draft: null, alternativeID: null, manualCopy: false, committing: false };
  handoff = flow;
  for (const name of ["handoffChoices", "handoffPreview", "prepareHandoff", "copyHandoff", "saveHandoff", "openHandoff"])
    el(name).hidden = true;
  openDialog("handoffDialog");
  if (id) {
    await prepareHandoff(flow, id);
    return;
  }
  handoffStatus("元のセッションを取得中…");
  try {
    const { choices, alternativeID, alternativeName } = await action("handoffChoices", { notice });
    if (handoff !== flow) return;
    if (!choices.length) {
      handoffStatus("対象のセッションを選べません。" + (alternativeName ? " 切り替え先  " + alternativeName : ""));
      if (alternativeID) {
        flow.alternativeID = alternativeID;
        el("openHandoff").textContent = "新しいセッションを開く";
        el("openHandoff").hidden = el("openHandoff").disabled = false;
      }
      return;
    }
    el("handoffSource").replaceChildren(new Option("セッションを選択", ""),
      ...choices.map((item) => new Option(item.title, item.id)));
    el("handoffChoices").hidden = el("prepareHandoff").hidden = false;
    el("prepareHandoff").disabled = true;
    handoffStatus("");
  } catch (error) {
    if (handoff === flow) handoffStatus(error.message, true);
  }
}

async function prepareHandoff(flow, id) {
  el("handoffSource").disabled = el("prepareHandoff").disabled = true;
  handoffStatus("引き継ぎメモを準備中…");
  try {
    const draft = await action("prepareHandoff", { id, notice: flow.notice });
    if (handoff !== flow) return;
    flow.draft = draft;
    el("handoffSessionTitle").textContent = draft.title;
    el("handoffTarget").textContent = draft.target
      ? "切り替え先　" + draft.target + (draft.targetService === "Antigravity" ? "（モデルグループは起動後に選択）" : "")
      : "現在使える切り替え先がありません";
    el("handoffFolder").textContent = "作業フォルダ  " + draft.folder;
    el("handoffMemo").value = draft.memo;
    el("openHandoff").textContent = "メモをコピーして開く";
    el("handoffChoices").hidden = el("prepareHandoff").hidden = true;
    el("handoffPreview").hidden = el("copyHandoff").hidden = el("saveHandoff").hidden = el("openHandoff").hidden = false;
    el("openHandoff").disabled = !draft.target;
    handoffStatus("");
    el("handoffMemo").focus();
  } catch (error) {
    if (handoff === flow) handoffStatus(error.message, true);
  } finally {
    if (handoff === flow) el("handoffSource").disabled = el("prepareHandoff").disabled = false;
  }
}

async function finishHandoff(open) {
  const flow = handoff;
  if (!flow || flow.committing || (!flow.draft && !(open && flow.alternativeID))) return;
  if (open && flow.draft && !flow.manualCopy && !el("handoffMemo").value.trim()) {
    handoffStatus("引き継ぎメモを入力してください。", true);
    return;
  }
  flow.committing = true;
  el("closeHandoff").disabled = el("saveHandoff").disabled = el("openHandoff").disabled = true;
  try {
    if (open) {
      if (flow.draft) {
        if (!flow.manualCopy) {
          const memo = el("handoffMemo");
          try {
            await navigator.clipboard.writeText(memo.value);
          } catch {
            if (handoff === flow) {
              flow.manualCopy = true;
              memo.focus();
              memo.select();
              el("openHandoff").textContent = "引き継ぎ先を開く";
              handoffStatus("選択したメモを ⌘C でコピーしてから開いてください。");
            }
            return;
          }
        }
        if (handoff !== flow || !handoffDialog.open) return;
        await action("openHandoff", { id: flow.draft.id });
      } else await action("openAlternative", { notice: flow.notice, value: flow.alternativeID });
      if (handoff === flow) handoffDialog.close();
    } else {
      const { path } = await action("saveHandoff", { id: flow.draft.id, memo: el("handoffMemo").value });
      if (handoff === flow) handoffStatus("保存先  " + path);
    }
  } catch (error) {
    if (handoff === flow) handoffStatus(error.message, true);
  } finally {
    flow.committing = false;
    if (handoff === flow) {
      el("closeHandoff").disabled = el("saveHandoff").disabled = false;
      el("openHandoff").disabled = !(flow.draft?.target || flow.alternativeID);
    }
  }
}

el("handoffSource").onchange = (event) => { el("prepareHandoff").disabled = !event.target.value; };
el("prepareHandoff").onclick = () => prepareHandoff(handoff, el("handoffSource").value);
el("copyHandoff").onclick = async () => {
  const flow = handoff;
  const memo = el("handoffMemo");
  if (!flow?.draft || !memo.value) return;
  try {
    await navigator.clipboard.writeText(memo.value);
    if (handoff === flow) handoffStatus("メモをコピーしました。");
  } catch {
    if (handoff === flow) {
      memo.select();
      handoffStatus("選択したメモを ⌘C でコピーしてください。");
    }
  }
};
el("saveHandoff").onclick = () => finishHandoff(false);
el("openHandoff").onclick = () => finishHandoff(true);
el("closeHandoff").onclick = () => handoffDialog.close();
handoffDialog.oncancel = (event) => { if (handoff?.committing) event.preventDefault(); };
handoffDialog.onclose = () => {
  if (handoffDialog.open) return;
  handoff = null;
  el("handoffMemo").value = "";
  el("handoffFolder").textContent = el("handoffSessionTitle").textContent = "";
  el("handoffSource").replaceChildren();
};
