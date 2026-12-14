import claudeIcon from "./assets/harness_claude.png";
import codexIcon from "./assets/harness_codex.png";
import agyIcon from "./assets/harness_agy.png";

export const clients = ["claude", "codex", "agy"] as const;
export type ClientKind = typeof clients[number];
export const clientName = { claude: "Claude Code", codex: "Codex", agy: "Antigravity" };
const clientIcon = { claude: claudeIcon, codex: codexIcon, agy: agyIcon };

export function ClientPicker({ client, select, showNames = false, disabled }: {
  client: ClientKind;
  select: (client: ClientKind) => void;
  showNames?: boolean;
  disabled?: boolean;
}) {
  return <div className="segmented-control" role="group" aria-label="选择客户端">
    {clients.map(kind => <button key={kind} type="button" aria-label={clientName[kind]} title={clientName[kind]}
      aria-pressed={client === kind} disabled={disabled} onClick={() => select(kind)}>
      <img src={clientIcon[kind]} width="18" height="18" alt="" draggable={false} data-client={kind} />
      {showNames && <span>{clientName[kind]}</span>}
    </button>)}
  </div>;
}
