import {openTrees} from "./open_trees.js"
import {keptQuestions} from "./ask_kept.js"
import {workbenchRoom} from "./workbench_room.js"

// What a page tells its server when it connects. Phoenix also asks with no page, for the socket's
// address, where a long list would not fit.
//
// A page with a prefix is one of another machine, in a frame of this Ontic
// (ontic.decision.peer_ui_embed). It has this Ontic's storage, so it says only how to show things
// here. What the owner asked, opened or picked in this browser stays off that machine.
export const connectParams = ({prefix, csrf, tab, page}) => {
  const shown = {
    _csrf_token: csrf,
    browser_zone: Intl.DateTimeFormat().resolvedOptions().timeZone,
    zone: localStorage.getItem("ontic-zone"),
    clock: localStorage.getItem("ontic-clock"),
    ...(page && {workbench_room: workbenchRoom()}),
  }
  if (prefix) return shown
  return {
    ...shown,
    usage_domain: tab.usage_domain,
    rail_project: tab.rail_project,
    ...(page && {open_trees: openTrees(), kept: keptQuestions()}),
  }
}
