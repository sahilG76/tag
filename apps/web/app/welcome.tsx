import type { ReactNode } from "react";

const COLUMNS = [
  [1.25, 1.4, 0.8, 1.0, 1.5],
  [0.9, 1.3, 1.45, 0.75, 1.2],
  [0.7, 1.35, 1.0, 0.85, 1.4, 0.9],
];

/** The app's Welcome look: a staged profile fading into the ground, the name and tagline, then the page's actions. */
export function Welcome({ children }: { children: ReactNode }) {
  return (
    <main className="page">
      <StagedProfile />
      <h1 className="wordmark">tag</h1>
      <p className="title">
        Your taste,
        <br />
        all in one place.
      </p>
      <p className="muted">
        Collect products from any store into boards. Share them with friends, not strangers.
      </p>
      <div className="actions">{children}</div>
    </main>
  );
}

function StagedProfile() {
  return (
    <div className="staged" aria-hidden="true">
      <div className="staged-owner">
        <span className="staged-initial">R</span>
        <strong>rio's Tags</strong>
        <span className="staged-count">· 214</span>
      </div>
      <div className="staged-grid">
        {COLUMNS.map((heights) => (
          <div className="staged-column" key={heights.join()}>
            {heights.map((height) => (
              <div className="staged-photo" key={height} style={{ aspectRatio: 1 / height }} />
            ))}
          </div>
        ))}
      </div>
    </div>
  );
}
