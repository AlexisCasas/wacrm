import { Component, createRef, type ReactNode } from "react";

interface Props {
  activeId: string | null;
  /** Ids of the rendered rows, in display order. */
  ids: readonly string[];
  children: ReactNode;
}

type Anchor = { row: Element; top: number } | null;

/**
 * Keeps the list visually still when the open conversation jumps ahead of
 * others (e.g. after sending). Without this the browser's scroll anchoring
 * follows the moved row and scrolls the list to the top with it.
 *
 * A class because only getSnapshotBeforeUpdate can read the DOM right before
 * React moves the rows.
 */
export class KeepListPosition extends Component<Props> {
  private list = createRef<HTMLDivElement>();

  private viewport() {
    return this.list.current?.closest('[data-slot="scroll-area-viewport"]');
  }

  getSnapshotBeforeUpdate(prev: Props): Anchor {
    const { activeId, ids } = this.props;
    if (!activeId || prev.ids === ids) return null;
    const from = prev.ids.indexOf(activeId);
    const to = ids.indexOf(activeId);
    if (from < 0 || to < 0) return null;
    // Only a real reorder: a row that was ahead of it is now behind it.
    // Filtering shifts indexes too, but never changes relative order.
    const ahead = new Set(prev.ids.slice(0, from));
    if (!ids.slice(to + 1).some((id) => ahead.has(id))) return null;

    const viewport = this.viewport();
    // At the very top the user should simply see it arrive.
    if (!viewport || viewport.scrollTop <= 0) return null;
    const edge = viewport.getBoundingClientRect().top;
    for (const row of this.list.current!.querySelectorAll("[data-conversation-id]")) {
      if (row.getAttribute("data-conversation-id") === activeId) continue;
      const rect = row.getBoundingClientRect();
      if (rect.bottom > edge) return { row, top: rect.top };
    }
    return null;
  }

  componentDidUpdate(_prevProps: Props, _prevState: unknown, anchor: Anchor) {
    const viewport = this.viewport();
    if (!anchor || !viewport || !anchor.row.isConnected) return;
    viewport.scrollTop += anchor.row.getBoundingClientRect().top - anchor.top;
  }

  render() {
    return (
      <div ref={this.list} className="flex flex-col">
        {this.props.children}
      </div>
    );
  }
}
