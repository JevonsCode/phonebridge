// Allow a late pong after a brief pause without keeping a silent peer around.
// A valid inbound message is also evidence that this socket is still usable.
export class Heartbeat {
  private unanswered = 0;
  received() {
    this.unanswered = 0;
  }
  canPing() {
    if (this.unanswered >= 2) return false;
    this.unanswered++;
    return true;
  }
}

export const heartbeatMs = 12000;
