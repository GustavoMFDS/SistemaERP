package domain

// TenantMembership identifies a company with an explicit active user membership.
type TenantMembership struct {
	ID        string `json:"id"`
	LegalName string `json:"legal_name"`
	CNPJ      string `json:"cnpj"`
}
