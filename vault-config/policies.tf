# One policy per role, each in its own HCL file so diffs in MRs are readable.
resource "vault_policy" "this" {
  for_each = toset(["vault-operator", "dba", "app-developer", "demo-app"])

  name   = each.key
  policy = file("${path.module}/policies/${each.key}.hcl")
}
