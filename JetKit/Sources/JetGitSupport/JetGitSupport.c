#include "JetGitSupport.h"
#include <git2.h>
#include <git2/sys/transport.h>

static int reject_ssh(git_transport **out, git_remote *remote, void *param)
{
    git_error_set_str(GIT_ERROR_NET, "Jet supports only HTTPS and HTTP Git remotes.");
    return GIT_EINVALID;
}

int jet_git_init(void)
{
    int result = git_libgit2_init();
    if (result < 0)
        return result;

    // Unregister only removes custom transports. Shadow the built-in SSH schemes.
    if ((result = git_transport_register("ssh", reject_ssh, NULL)) < 0 ||
        (result = git_transport_register("ssh+git", reject_ssh, NULL)) < 0 ||
        (result = git_transport_register("git+ssh", reject_ssh, NULL)) < 0 ||
        (result = git_libgit2_opts(GIT_OPT_SET_SERVER_CONNECT_TIMEOUT, 30000)) < 0)
        return result;

    return git_libgit2_opts(GIT_OPT_SET_SERVER_TIMEOUT, 120000);
}
