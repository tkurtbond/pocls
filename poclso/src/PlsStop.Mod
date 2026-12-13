MODULE PlsStop; (* The requests to stop: StopRequests's, and SIGHUP *)

(* Ported from pocls/server.py at fdb3ce5: main's signal handlers, which
   end pocls on SIGTERM and SIGHUP as exit does. StopRequests catches
   SIGINT and SIGTERM; SIGHUP, which an editor's end may send, is caught
   here, by PlsStop.c, in the same way: once, the next ending the program
   at once (D4.4h). A SIGHUP ignored when poclso starts (nohup) stays
   ignored. *)

IMPORT SYSTEM, StopRequests;

PROCEDURE ["C", "plsstop_catch_hang_up"] CCatchHangUp;
PROCEDURE ["C", "plsstop_hung_up"] CHungUp(): SYSTEM.INT32;

PROCEDURE Catch*;
(* catches the next SIGINT, SIGTERM and SIGHUP *)
BEGIN
  StopRequests.Catch; CCatchHangUp
END Catch;

PROCEDURE Requested*(): BOOLEAN;
(* TRUE once one has been caught *)
BEGIN
  RETURN (StopRequests.Latest() # StopRequests.none) OR (CHungUp() # 0)
END Requested;

END PlsStop.
