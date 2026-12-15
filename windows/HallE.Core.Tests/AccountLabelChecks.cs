using System.Globalization;
using HallE.Core;

// Account lists follow the Windows display language; pin it so the checks do
// not depend on the language of the machine running them.
internal static class AccountLabelChecks
{
    public static void Run(Action<bool, string> check)
    {
        var original = CultureInfo.CurrentUICulture;
        try
        {
            var project = new AccountProject("p1", null, 1, false, false);
            var recording = new AccountRecording("0123456789abcdef", null, true, false);
            var invite = new Invitation("i1", "Ventas", null, null, "member", false, true);
            var membership = new Membership("p2", "Ventas", "u1", "pending_approval", "admin", null);
            var unknown = new Membership("p3", "Ops", "u1", "suspended", "auditor", null);

            CultureInfo.CurrentUICulture = new CultureInfo("es-CL");
            check(project.ToString() == "Proyecto sin nombre"
                  && recording.ToString() == "Transcripción · 0123456789abcdef"
                  && invite.ToString() == "Ventas · Quien invita · Miembro"
                  && membership.ToString() == "Ventas · Administrador · Pendiente de aprobación",
                "Account labels are Spanish when Windows is in Spanish");

            CultureInfo.CurrentUICulture = new CultureInfo("en-US");
            check(project.ToString() == "Unnamed project"
                  && recording.ToString() == "Transcript · 0123456789abcdef"
                  && membership.ToString() == "Ventas · Admin · Pending approval",
                "Account labels are English otherwise");
            check(unknown.ToString() == "Ops · auditor · suspended", "Unknown account roles and statuses stay as sent");
        }
        finally
        {
            CultureInfo.CurrentUICulture = original;
        }
    }
}
