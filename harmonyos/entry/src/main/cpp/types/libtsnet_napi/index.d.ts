export const setInterfaces: (json: string) => void;
export const start: (
  stateDir: string,
  hostname: string,
  authKey: string,
  controlURL: string,
  forwardPort: number
) => void;
export const stop: () => void;
export const statusJson: () => string;
