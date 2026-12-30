#include <linux/init.h>
#include <linux/module.h>

static int __init hello_init(void)
{
	pr_info("hello from a module\n");
	return 0;
}

static void __exit hello_exit(void)
{
	pr_info("goodbye from a module\n");
}

module_init(hello_init);
module_exit(hello_exit);
MODULE_DESCRIPTION("Example module for the macaway kernel");
MODULE_LICENSE("GPL");
