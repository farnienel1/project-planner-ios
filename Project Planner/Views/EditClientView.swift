//
//  EditClientView.swift
//  Project Planner
//
//  Created by Assistant on 27/10/2025.
//

import SwiftUI

struct EditClientView: View {
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject private var smartCache: SmartCacheService
    @EnvironmentObject var userStore: UserStore
    @Environment(\.dismiss) private var dismiss
    
    let client: Client
    
    @State private var clientName: String
    @State private var clientEmail: String
    @State private var clientPhone: String
    @State private var clientAddress: String
    @State private var isLoading = false
    @State private var showingDeleteAlert = false
    /// The client the boxes were filled from. `client` can follow the screen behind; this never changes.
    @State private var opened: Client
    /// Why the client was not deleted; nil when nothing was refused.
    @State private var deleteRefusal: String?
    /// Why the changes were not saved; nil when nothing was refused.
    @State private var saveRefusal: String?
    
    init(client: Client) {
        self.client = client
        _opened = State(initialValue: client)
        _clientName = State(initialValue: client.name)
        _clientEmail = State(initialValue: client.email ?? "")
        _clientPhone = State(initialValue: client.phone ?? "")
        _clientAddress = State(initialValue: client.address ?? "")
    }
    
    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Client Information")) {
                    TextField("Client Name", text: $clientName)
                        .accessibilityIdentifier("editClient.clientName")
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                    
                    TextField("Email", text: $clientEmail)
                        .accessibilityIdentifier("editClient.email")
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                        .keyboardType(.emailAddress)
                        .autocapitalization(.none)
                    
                    TextField("Phone", text: $clientPhone)
                        .accessibilityIdentifier("editClient.phone")
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                        .keyboardType(.phonePad)
                    
                    TextField("Address", text: $clientAddress)
                        .accessibilityIdentifier("editClient.address")
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                }
                
                Section {
                    Button(action: saveClient) {
                        HStack {
                            if isLoading {
                                ProgressView()
                                    .scaleEffect(0.8)
                            }
                            Text("Save Changes")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(isFormValid && canSave ? PPColor.brand : Color.gray,
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .foregroundStyle(.white)
                    }
                    .accessibilityIdentifier("editClient.saveChanges")
                    .disabled(!isFormValid || isLoading || !canSave)

                    if !canSave {
                        OnlineOnlyNotice(action: .saveClient, isOnline: smartCache.isOnline)
                    }
                }
                .listRowBackground(Color.clear)
                
                // RULEBOOK 1.158.0 §35 `canDeleteClient` (owner 23 Dec): only admins see Delete client.
                if userStore.canDeleteClient() {
                    Section {
                        Button(action: {
                            showingDeleteAlert = true
                        }) {
                            HStack {
                                Spacer()
                                Text("Delete Client")
                                    .fontWeight(.semibold)
                                    .foregroundStyle(canDelete ? PPColor.danger : Color.gray)
                                Spacer()
                            }
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(PPColor.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                            .accessibilityIdentifier("editClient.deleteClient")
                            .disabled(!canDelete)
                    }
                    .listRowBackground(Color.clear)
                }
            }
            .scrollContentBackground(.hidden)
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle("Edit Client")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") {
                        dismiss()
                    }
                        .fontWeight(.semibold)
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("editClient.cancel")
                }
            }
            .alert("Delete Client", isPresented: $showingDeleteAlert) {
                Button("Cancel", role: .cancel) {}
                    .accessibilityIdentifier("editClient.cancel2")
                Button("Delete", role: .destructive) {
                    deleteClient()
                }
                    .accessibilityIdentifier("editClient.delete")
            } message: {
                Text("Are you sure you want to delete \(client.name)? This action cannot be undone.")
            }
            .alert("Not deleted", isPresented: Binding(get: { deleteRefusal != nil }, set: { if !$0 { deleteRefusal = nil } })) {
                Button("OK", role: .cancel) { deleteRefusal = nil }
                    .accessibilityIdentifier("editClient.notDeletedOk")
            } message: {
                Text(deleteRefusal ?? "")
            }
            .alert("Not saved", isPresented: Binding(get: { saveRefusal != nil }, set: { if !$0 { saveRefusal = nil } })) {
                Button("OK", role: .cancel) { saveRefusal = nil }
                    .accessibilityIdentifier("editClient.notSavedOk")
            } message: {
                Text(saveRefusal ?? "")
            }
        }
    }
    
    /// RULEBOOK §2 `clients.save`: online only, so its buttons are grey with no signal.
    private var canSave: Bool { OfflinePolicy.isEnabled(.saveClient, isOnline: smartCache.isOnline) }
    private var canDelete: Bool { OfflinePolicy.isEnabled(.deleteClient, isOnline: smartCache.isOnline) }

    private var isFormValid: Bool {
        return !clientName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    
    private func saveClient() {
        guard isFormValid else { return }
        
        isLoading = true
        
        let updatedClient = Client(
            id: client.id,
            name: clientName.trimmingCharacters(in: .whitespacesAndNewlines),
            contactPerson: client.contactPerson,
            email: clientEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : clientEmail.trimmingCharacters(in: .whitespacesAndNewlines),
            phone: clientPhone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : clientPhone.trimmingCharacters(in: .whitespacesAndNewlines),
            address: clientAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : clientAddress.trimmingCharacters(in: .whitespacesAndNewlines),
            firestoreDocumentId: client.firestoreDocumentId
        )
        
        Task {
            let refusal = await projectStore.updateClient(updatedClient, openedAs: opened)
            await MainActor.run {
                isLoading = false
                // A failed save is shown and what was typed stays; the screen closes once it is saved.
                if let refusal {
                    saveRefusal = refusal
                } else {
                    dismiss()
                }
                Feedback.saved(refusal: refusal)
            }
        }
    }
    
    private func deleteClient() {
        Task {
            let refusal = await projectStore.deleteClient(client, by: userStore.displayUser)
            await MainActor.run {
                // Said to be deleted only once the server confirmed it; a refusal is shown and the client stays.
                if let refusal {
                    deleteRefusal = refusal
                } else {
                    dismiss()
                }
                Feedback.saved(refusal: refusal)
            }
        }
    }
}

